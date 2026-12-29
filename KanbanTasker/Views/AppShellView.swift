import SwiftUI
#if os(iOS)
import UIKit
#endif
#if DEBUG
import OSLog
#endif

enum AppPage: String, CaseIterable, Identifiable {
    case today = "Today"
    case boards = "Boards"
    case plate = "My Plate"
    case calendar = "Calendar"
    case scheduler = "Scheduler"
    case microsoftTodo = "Microsoft To Do"
    case lists = "Lists"
    case ai = "AI Assistant"
    case tags = "Tags"
    case subscribe = "Plans & Billing"
    case settings = "Settings"

    var id: String { rawValue }

    /// Keep the legacy destination identity while removing it from primary UI.
    static var primaryPages: [AppPage] { allCases.filter { $0 != .microsoftTodo } }
    var sidebarParent: AppPage { self == .microsoftTodo ? .settings : self }

    var icon: String {
        switch self {
        case .today: "sun.max"
        case .boards: "rectangle.3.group"
        case .plate: "tray.full"
        case .calendar: "calendar"
        case .scheduler: "calendar.badge.clock"
        case .microsoftTodo: "checklist"
        case .lists: "list.bullet.rectangle"
        case .ai: "sparkles"
        case .tags: "tag"
        case .subscribe: "crown"
        case .settings: "gearshape"
        }
    }
}

private enum PhoneTab: String, CaseIterable, Identifiable {
    case today = "Today"
    case boards = "Boards"
    case plate = "My Plate"
    case calendar = "Calendar"
    case more = "More"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .today: "sun.max"
        case .boards: "rectangle.3.group"
        case .plate: "tray.full"
        case .calendar: "calendar"
        case .more: "ellipsis"
        }
    }
}

/// Workspaces is a secondary destination, not a primary sidebar page. All More
/// links use the same value-based stack, including Settings' legacy AppPage links.
enum MoreWorkspaceDestination: Hashable {
    case workspaces
}

struct AppSplitNavigationState: Equatable {
    var page: AppPage = .today
    var selectedBoardID: Int?

    mutating func selectPage(_ page: AppPage) {
        selectedBoardID = nil
        self.page = page
    }

    mutating func openBoard(_ boardID: Int) {
        page = .boards
        selectedBoardID = boardID
    }

    mutating func closeBoard() {
        selectedBoardID = nil
    }
}

typealias HostedWorkspaceAccessPresentation = HostedWorkspaceAccessResolution.Presentation

private struct AppShellKoraAccessObservation: Equatable {
    let workspacePresentation: HostedWorkspaceAccessPresentation
    let aiAccess: BillingFeatureAccess
    let subscriptionSource: SubscriptionPresentationSource?
}

struct AppShellView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(PushNotificationManager.self) private var pushNotifications
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(WhatsNewStore.self) private var whatsNew
    @Environment(KoraPresentationCoordinator.self) private var kora
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(WorkspaceAccessRefreshCoordinator.self) private var workspaceAccessRefreshCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var phoneTab: PhoneTab = .today
    @State private var phoneMorePath = NavigationPath()
    @State private var splitNavigation = AppSplitNavigationState()
    @State private var lastBillingWorkspaceAccessRevision = 0
    @State private var announcementToastDismissTask: Task<Void, Never>?
    @State private var detailedAnnouncement: AppAnnouncement?
    @State private var whatsNewPresentationOwner = UUID()
    #if DEBUG
    @State private var appStoreScreenshotRoute = AppStoreScreenshotRoute.resolve()
    @State private var isPreparingAppStoreScreenshotRoute = false
    @State private var isApplyingAppStoreScreenshotRoute = false
    @State private var didApplyAppStoreScreenshotRoute = false
    @State private var appStoreScreenshotRouteTerminalFailure: String?
    @State private var appStoreScreenshotBoardID: Int?
    @State private var appStorePreviewMode = AppStorePreviewMode.resolve()
    @State private var didStartAppStorePreview = false
    private static let appStoreCaptureLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "KanbanTasker",
        category: "AppStoreCapture"
    )
    #endif

    private var platform: KTPlatformContext {
        KTPlatformContext.current(horizontalSizeClass: horizontalSizeClass)
    }

    private var usesSidebarNavigation: Bool {
        platform.usesSidebarNavigation
    }

    private var shouldShowInitialAccessCheck: Bool {
        if store.isAuthenticated, workspaceAccessPresentation.isChecking {
            return true
        }
        return store.isAuthenticated
            && !store.hasCompletedInitialAccessCheck
            && !workspaceAccessPresentation.blocksWorkspaceContent
            && (store.usesBoundedDiscoveryCatalogs || store.boards.isEmpty && store.tasks.isEmpty)
    }

    private var workspaceAccessResolution: HostedWorkspaceAccessResolution {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled,
            billingAccess: billing.workspaceAccess,
            billingIssue: billing.billingAvailabilityIssue,
            accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
            billingRevision: billing.workspaceAccessRefreshRevision
        )
    }

    private var workspaceAccessPresentation: HostedWorkspaceAccessPresentation {
        workspaceAccessResolution.presentation
    }

    private var koraAccessObservation: AppShellKoraAccessObservation {
        AppShellKoraAccessObservation(
            workspacePresentation: workspaceAccessPresentation,
            aiAccess: billing.aiAccess,
            subscriptionSource: subscriptionPresentation.request?.source
        )
    }

    private var sidebarPages: [AppPage] {
        AppPage.primaryPages.filter { page in
            page != .subscribe || billing.commerceVisible
        }
    }

    private var sidebarSelection: Binding<AppPage> {
        Binding(
            get: { splitNavigation.page.sidebarParent },
            set: { splitNavigation.selectPage($0) }
        )
    }

    private var isSplitDetailWorkspaceBacked: Bool {
        if splitNavigation.page == .boards, splitNavigation.selectedBoardID != nil {
            return true
        }
        return isWorkspaceBacked(splitNavigation.page)
    }

    private func isWorkspaceBacked(_ page: AppPage) -> Bool {
        switch page {
        case .today, .boards, .plate, .calendar, .scheduler, .lists, .ai, .tags:
            return true
        case .subscribe, .settings, .microsoftTodo:
            return false
        }
    }

    #if os(macOS)
    private var commandContext: WorkspaceCommandContext? {
        guard !store.hasPendingAccountDeletion, !billing.hasPendingAccountDeletion,
              !store.isTaskEditorPresented, !store.isPreparingTaskCreation,
              !billing.isPerformingStoreKitOperation, subscriptionPresentation.request == nil,
              detailedAnnouncement == nil, store.errorMessage == nil else { return nil }
        let canCreate = workspaceAccessPresentation == .available && store.canStartTask
        return WorkspaceCommandContext(
            pages: sidebarPages, navigation: $splitNavigation, navigate: { sidebarSelection.wrappedValue = $0 },
            newTask: canCreate ? { store.startTask() } : nil)
    }
    #endif

    var body: some View {
        @Bindable var store = store
        Group {
            if store.isAuthenticated && (store.hasPendingAccountDeletion || billing.hasPendingAccountDeletion) {
                AccountDeletionSheet(
                    authUser: store.authService.currentUser,
                    onDeleted: { await store.handleAccountDeleted(message: $0) },
                    onSessionExpired: { await store.handleSessionExpired() },
                    recoveryOnly: true
                )
            } else if !usesSidebarNavigation {
                TabView(selection: $phoneTab) {
                    ForEach(PhoneTab.allCases) { tab in
                        phonePage(tab)
                            .tabItem { Label(tab.rawValue, systemImage: tab.icon) }
                            .tag(tab)
                    }
                }
            } else {
                NavigationSplitView {
                    AppSidebarView(
                        pages: sidebarPages,
                        selection: sidebarSelection,
                        workspaceSelectionIsEnabled: workspaceAccessPresentation == .available
                    ) {
                        await refreshWorkspaceAccessAfterBillingChange(force: true)
                        await announcements.refresh(isSignedIn: store.isSignedIn)
                    }
                    #if os(macOS)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 340)
                    #endif
                } detail: {
                    if splitNavigation.page == .ai,
                       KoraWorkspaceGatePresentationPolicy.keepsKoraDetailMounted(
                           workspacePresentation: workspaceAccessPresentation,
                           aiAccess: billing.aiAccess,
                           isInitialAccessCheck: shouldShowInitialAccessCheck,
                           isPresentingPlans: subscriptionPresentation.isPresenting(.aiCredits)
                       ) {
                        // Keep Kora's presentation host alive while its own
                        // fail-closed branch hides the retained transcript.
                        AiAssistantView()
                    } else if workspaceAccessPresentation.blocksWorkspaceContent,
                       isSplitDetailWorkspaceBacked {
                        WorkspaceAccessGateView(presentation: workspaceAccessPresentation) {
                            await refreshWorkspaceAccessAfterBillingChange(force: true)
                        }
                    } else if splitNavigation.page != .today, workspaceAccessPresentation.isChecking,
                              isSplitDetailWorkspaceBacked {
                        WorkspaceAccessCheckingView()
                    } else if splitNavigation.page == .boards, let boardID = splitNavigation.selectedBoardID {
                        BoardDetailView(boardId: boardID) {
                            splitNavigation.closeBoard()
                        }
                    } else {
                        pageContent(splitNavigation.page)
                    }
                }
            }
        }
        .onChange(of: billing.hasPendingAccountDeletion) { _, pending in
            if pending { store.markAccountDeletionPending() }
            if pending { whatsNew.cancelPresentation() }
        }
        .task(id: store.accountSessionGeneration) {
            guard let accountID = store.authService.currentUser?.id else { return }
            let generation = store.accountSessionGeneration
            let baseURL = store.configuration.apiBaseURL
            let saved = try? await AccountDeletionReceiptStore(baseURL: baseURL, accountID: accountID).read()
            guard !Task.isCancelled, generation == store.accountSessionGeneration,
                  baseURL == store.configuration.apiBaseURL, store.authService.currentUser?.id == accountID else { return }
            if saved != nil { store.markAccountDeletionPending() }
        }
        #if os(macOS)
        .focusedSceneValue(\.workspaceCommands, commandContext)
        .background {
            MacWindowToolbarSeparator()
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        #endif
        .environment(\.ktPlatformContext, platform)
        .task {
            reconcileKoraAccess(billing.aiAccess)
            if let recovery = billing.accountAccessRecovery {
                await store.handleAccountAccessRecovery(recovery)
                return
            }
            await refreshAccessBeforeRoutingNotifications { revision in
                if let revision {
                    await refreshWorkspaceAccessAfterBillingChange(force: true, postStoreKitRevision: revision)
                } else {
                    await refreshInitialWorkspaceAccessIfNeeded()
                }
            }
            #if DEBUG
            await prepareAppStoreCaptureIfNeeded()
            #endif
            // Only consider this at initial shell setup, never on renewal or
            // foreground refresh. Skip rather than interrupt an existing flow.
            // An inactive or closed window must not use the active window’s chance.
            guard !Task.isCancelled, scenePhase == .active else { return }
            whatsNew.considerAutomaticPresentation(isSafeToPresent:
                store.isSignedIn
                    && workspaceAccessPresentation == .available
                    && !shouldShowInitialAccessCheck && !store.shouldShowWorkspaceLoading
                    && !store.hasPendingAccountDeletion && !billing.hasPendingAccountDeletion
                    && !store.isTaskEditorPresented && !store.isPreparingTaskCreation
                    && store.requestedAppPage == nil && store.errorMessage == nil
                    && !billing.isPerformingStoreKitOperation && !kora.isPresented
                    && subscriptionPresentation.request == nil && detailedAnnouncement == nil
                    && phoneTab == .today && phoneMorePath.isEmpty
                    && splitNavigation.page == .today && splitNavigation.selectedBoardID == nil,
                owner: whatsNewPresentationOwner
            )
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                await checkForegroundAccess()
            }
        }
        #if os(iOS)
        .onChange(of: billing.isPerformingStoreKitOperation) { _, isBusy in
            guard scenePhase == .active else { return }
            if isBusy {
                PushNotificationAppDelegate.storeKitOperationBegan()
            } else if PushNotificationAppDelegate.postStoreKitRevision != nil {
                Task { await checkForegroundAccess() }
            }
        }
        #endif
        .onChange(of: billing.workspaceAccessRefreshRevision) { _, revision in
            guard revision != lastBillingWorkspaceAccessRevision else { return }
            lastBillingWorkspaceAccessRevision = revision
            Task {
                await refreshWorkspaceAccessFromBillingSignal(revision: revision)
            }
        }
        .onChange(of: billing.authoritativeBillingRefreshRevision) { _, _ in
            noteAuthoritativeBillingRefreshCompletionIfCurrent()
        }
        .onChange(of: billing.accountAccessRecovery) { _, recovery in
            guard let recovery else { return }
            Task {
                await store.handleAccountAccessRecovery(recovery)
            }
        }
        .onChange(of: billing.overviewState) { _, state in
            store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
            if state == .disabled, workspaceAccessResolution.permitsWorkspaceOperations {
                store.writeCachedWidgetAgendaSnapshot()
            }
        }
        .onChange(of: koraAccessObservation) { previous, current in
            handleKoraAccessObservationChange(from: previous, to: current)
        }
        .onChange(of: store.requestedAppPage) { _, page in
            guard let page else { return }
            route(to: page)
            store.requestedAppPage = nil
        }
        // Registration follows access; the editor must not wait for these network calls.
        .task(id: notificationRegistrationOwner) {
            guard notificationRegistrationOwner != nil else { return }
            await pushNotifications.bootstrapIfPossible(isSignedIn: true)
        }
        .onChange(of: store.selectedWorkspaceId) { _, _ in
            splitNavigation.closeBoard()
        }
        .onChange(of: announcements.dismissalMessage) { _, message in
            guard message != nil else { return }
            announcementToastDismissTask?.cancel()
            announcementToastDismissTask = Task {
                try? await Task.sleep(for: .seconds(2))
                await MainActor.run {
                    announcements.clearDismissalMessage()
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let announcement = announcements.currentAnnouncement {
                AppAnnouncementBannerView(announcement: announcement) {
                    Task { await announcements.dismiss(announcement) }
                } showDetails: {
                    detailedAnnouncement = announcement
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .sheet(item: $detailedAnnouncement) { announcement in
            AppAnnouncementDetailSheet(announcement: announcement) {
                Task { await announcements.dismiss(announcement) }
            }
        }
        .modifier(WhatsNewPresentationHost())
        #if os(iOS)
        .fullScreenCover(isPresented: koraCoverIsPresented, onDismiss: completeKoraCoverDismissal) {
            AiAssistantView(showsDismissButton: true)
        }
        #endif
        .overlay {
            if store.shouldShowWorkspaceLoading
                && !shouldShowInitialAccessCheck
                && !workspaceAccessPresentation.blocksWorkspaceContent
            {
                ProgressView("Loading workspace")
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else if store.isPreparingTaskCreation {
                ProgressView("Preparing task...")
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .overlay(alignment: .bottom) {
            if let message = announcements.dismissalMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(.separator.opacity(0.25), lineWidth: 1)
                    }
                    .padding(.bottom, 18)
                    .padding(.horizontal, KTDesign.screenPadding)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .modifier(TaskEditorPresenter(store: store, platform: platform))
        .subscriptionPresentationHost(source: .microsoftTodo)
        .subscriptionPresentationHost(
            source: .workspaceGate
        ) {
            Task {
                await refreshWorkspaceAccessAfterBillingChange(force: true)
            }
        }
        .alert("Kanban Tasker", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .environment(\.whatsNewPresentationOwner, whatsNewPresentationOwner)
        .onDisappear {
            if whatsNew.presentationOwner == whatsNewPresentationOwner {
                whatsNew.cancelPresentation()
            }
        }
    }

    private func reconcileKoraAccess(_ access: BillingFeatureAccess) {
        kora.reconcileAccess(
            access,
            defersAuthoritativeCleanup: SubscriptionParentPresentationPolicy
                .defersFeatureCleanup(
                    whilePresentingPlans: subscriptionPresentation.isPresenting(.aiCredits)
                )
        )
    }

    #if os(iOS)
    private var koraCoverIsPresented: Binding<Bool> {
        Binding(
            get: { !usesSidebarNavigation && kora.isPresented },
            set: { isPresented in
                if !isPresented { kora.dismiss() }
            }
        )
    }

    private func completeKoraCoverDismissal() {
        Task { await kora.completeTaskNavigation(using: store) }
    }
    #endif

    private func handleKoraAccessObservationChange(
        from previous: AppShellKoraAccessObservation,
        to current: AppShellKoraAccessObservation
    ) {
        reconcileKoraAccess(current.aiAccess)
        guard previous.workspacePresentation != current.workspacePresentation else {
            return
        }

        let presentation = current.workspacePresentation
        store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
        guard presentation != .available else { return }
        if TaskEditorAccessPolicy.shouldDiscardEditor(for: presentation) {
            splitNavigation.closeBoard()
        }
        if TaskEditorAccessPolicy.shouldDiscardEditor(for: presentation),
           !subscriptionPresentation.isPresenting(.attachments) {
            store.closeTaskEditor()
        }
        if !subscriptionPresentation.isPresenting(.aiCredits),
           !KoraWorkspaceGatePresentationPolicy.retainsKoraPresentation(
               workspacePresentation: presentation,
               aiAccess: current.aiAccess
           ) {
            kora.dismiss()
        }
    }

    private func revalidateWorkspaceAccess(force: Bool) async -> Bool {
        guard store.isAuthenticated else { return false }
        let didRevalidate = await store.retryHostedWorkspaceAccess(
            billingIsEnabled: billing.isEnabled,
            force: force
        ) {
            guard billing.overviewState == .current,
                  billing.workspaceAccess == .allowed
            else {
                return .notAllowed
            }
            return .allowed(revision: billing.workspaceAccessRefreshRevision)
        }
        store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
        guard didRevalidate else {
            // A workspace-level 402 is still an authoritative completed
            // access cycle. Keep its subscription gate fresh without treating
            // a transport/bootstrap failure as success.
            return workspaceAccessPresentation.showsSubscriptionActions
        }
        return true
    }

    private var notificationRegistrationOwner: UInt? {
        store.isSignedIn && scenePhase == .active && workspaceAccessResolution.permitsWorkspaceOperations
            ? store.accountSessionGeneration : nil
    }

    private func checkForegroundAccess() async {
        await refreshAccessBeforeRoutingNotifications { revision in
            await refreshWorkspaceAccessAfterBillingChange(force: revision != nil, postStoreKitRevision: revision)
        }
    }

    private func refreshAccessBeforeRoutingNotifications(_ refresh: (UInt?) async -> Void) async {
        #if os(iOS)
        // An inactive iPad window may bootstrap, but cannot supersede the active
        // window's ticket. App-level backgrounding invalidates all older tickets.
        guard let ticket = PushNotificationAppDelegate.beginForegroundAccessCheck(isSceneActive: scenePhase == .active) else {
            if !billing.isPerformingStoreKitOperation { await refresh(nil) }
            return
        }
        await PushNotificationAppDelegate.verifyForegroundAccess(
            ticket: ticket,
            storeKitIsBusy: { billing.isPerformingStoreKitOperation },
            refresh: refresh
        )
        #else
        await refresh(nil)
        #endif
    }

    private func refreshInitialWorkspaceAccessIfNeeded() async {
        guard store.isAuthenticated else { return }
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        _ = await workspaceAccessRefreshCoordinator.refresh(trigger: .initial) {
            switch billing.overviewState {
            case .unresolved, .refreshing:
                if billing.startupWorkspaceAccess != nil { break }
                guard await billing.refreshAccountBilling(forceRefresh: true) else {
                    store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
                    return false
                }
            case .disabled, .current, .unavailable, .accountDeletionPending:
                break
            }
            guard !billing.requiresSignIn else { return false }
            lastBillingWorkspaceAccessRevision = billing.workspaceAccessRefreshRevision
            return await finishWorkspaceAccessRefresh(
                forceWorkspace: false,
                skipsCompletedDisabledBootstrap: true
            )
        }
    }

    private func refreshWorkspaceAccessAfterBillingChange(force: Bool, postStoreKitRevision: UInt? = nil) async {
        guard store.isAuthenticated else { return }
        if !force && billing.isPerformingStoreKitOperation {
            #if os(iOS)
            if scenePhase == .active { PushNotificationAppDelegate.deferForStoreKit() }
            #endif
            return
        }
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        let trigger = postStoreKitRevision.map(WorkspaceAccessRefreshTrigger.postStoreKit)
            ?? (force ? .explicit : .foreground)
        _ = await workspaceAccessRefreshCoordinator.refresh(trigger: trigger) {
            // The purchase's canonical read can satisfy only the Billing half
            // of this exact deferred check. Always revalidate the workspace.
            var alreadyCheckedBilling = false
            #if os(iOS)
            if let postStoreKitRevision, billing.overviewState == .current {
                alreadyCheckedBilling = PushNotificationAppDelegate.deliveryReadSatisfiesBillingCheck(
                    postStoreKitRevision, started: billing.lastSuccessfulDeliveryReadStart
                )
            }
            #endif
            if !alreadyCheckedBilling, !(await billing.refreshAccountBilling(forceRefresh: force)) {
                store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
                return false
            }
            guard !billing.requiresSignIn else { return false }
            lastBillingWorkspaceAccessRevision = billing.workspaceAccessRefreshRevision
            return await finishWorkspaceAccessRefresh(
                forceWorkspace: force,
                skipsCompletedDisabledBootstrap: false
            )
        }
    }

    private func finishWorkspaceAccessRefresh(
        forceWorkspace: Bool,
        skipsCompletedDisabledBootstrap: Bool
    ) async -> Bool {
        if skipsCompletedDisabledBootstrap, billing.startupWorkspaceAccess != nil {
            // Only initial discovery accepts the forced workspace-only decision.
            // Every retry, foreground cycle and purchase follows its existing
            // full-overview path. A matching full result keeps this revision.
            let valid = await store.revalidateStartupWorkspaceAccess(using: billing)
            store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
            return valid || workspaceAccessPresentation.showsSubscriptionActions
        }
        switch billing.overviewState {
        case .disabled:
            if skipsCompletedDisabledBootstrap,
               store.hasCompletedInitialAccessCheck,
               !store.isWorkspaceAccessLocked {
                store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
                return workspaceAccessResolution.permitsWorkspaceOperations
            }
            return await revalidateWorkspaceAccess(force: forceWorkspace)
        case .current:
            if billing.workspaceAccess == .allowed {
                return await revalidateWorkspaceAccess(force: forceWorkspace)
            }
            store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
            return true
        case .unresolved, .refreshing, .unavailable, .accountDeletionPending:
            store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
            return false
        }
    }

    private func refreshWorkspaceAccessFromBillingSignal(revision: Int) async {
        guard store.isAuthenticated else { return }
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        _ = await workspaceAccessRefreshCoordinator.refresh(
            trigger: .billingRevision(revision)
        ) {
            guard billing.overviewState == .current else { return false }
            guard billing.workspaceAccess == .allowed else {
                store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
                return true
            }
            return await revalidateWorkspaceAccessAfterBillingSignal()
        }
    }

    private func revalidateWorkspaceAccessAfterBillingSignal() async -> Bool {
        let billingRevision = billing.workspaceAccessRefreshRevision
        let didRevalidate = await store.revalidateHostedWorkspaceAccessAfterBillingSignal(
            for: billingRevision
        )
        store.applyHostedWorkspaceAccessResolutionToWidget(workspaceAccessResolution)
        return didRevalidate
    }

    private func noteAuthoritativeBillingRefreshCompletionIfCurrent() {
        guard store.isAuthenticated,
              billing.overviewState == .current
        else {
            return
        }
        let resolution = workspaceAccessResolution
        guard resolution.permitsWorkspaceOperations
                || resolution.presentation.showsSubscriptionActions
        else {
            return
        }
        workspaceAccessRefreshCoordinator.noteExternalAuthoritativeCycleCompleted(
            forAccountSessionGeneration: store.accountSessionGeneration
        )
    }

    private func route(to page: AppPage) {
        if !usesSidebarNavigation {
            switch page {
            case .today:
                phoneTab = .today
            case .boards:
                phoneTab = .boards
            case .plate:
                phoneTab = .plate
            case .calendar, .scheduler:
                phoneTab = .calendar
            case .microsoftTodo:
                phoneTab = .more
                phoneMorePath = NavigationPath(SettingsNavigationState.phoneImportPath)
            default:
                phoneTab = .more
            }
        } else {
            splitNavigation.selectPage(page)
        }
    }

    @ViewBuilder
    private func phonePage(_ tab: PhoneTab) -> some View {
        if workspaceAccessPresentation.blocksWorkspaceContent, tab != .more {
            WorkspaceAccessGateView(presentation: workspaceAccessPresentation) {
                await refreshWorkspaceAccessAfterBillingChange(force: true)
            }
        } else if shouldShowInitialAccessCheck, tab != .more, tab != .today {
            WorkspaceAccessCheckingView()
        } else {
            switch tab {
            case .today:
                todayPage
            case .boards:
                #if DEBUG
                if let appStoreScreenshotBoardID {
                    NavigationStack {
                        BoardDetailView(boardId: appStoreScreenshotBoardID)
                    }
                } else {
                    BoardView()
                }
                #else
                BoardView()
                #endif
            case .plate:
                MyPlateView()
            case .calendar:
                TaskCalendarView()
            case .more:
                MoreView(path: $phoneMorePath, workspaceAccessPresentation: workspaceAccessPresentation) {
                    await refreshWorkspaceAccessAfterBillingChange(force: true)
                }
            }
        }
    }

    @ViewBuilder
    private func pageContent(_ page: AppPage) -> some View {
        if workspaceAccessPresentation.blocksWorkspaceContent, isWorkspaceBacked(page) {
            WorkspaceAccessGateView(presentation: workspaceAccessPresentation) {
                await refreshWorkspaceAccessAfterBillingChange(force: true)
            }
        } else if page != .today, shouldShowInitialAccessCheck, isWorkspaceBacked(page) {
            WorkspaceAccessCheckingView()
        } else {
            switch page {
            case .today:
                todayPage
            case .boards:
                BoardView { boardId in
                    splitNavigation.openBoard(boardId)
                }
            case .plate:
                MyPlateView()
            case .calendar:
                TaskCalendarView()
            case .scheduler:
                SchedulerView()
            case .microsoftTodo:
                SettingsView(initialDestination: .microsoftTodo)
            case .lists:
                ListsView()
            case .ai:
                AiAssistantView()
            case .tags:
                TagsView()
            case .subscribe:
                if billing.commerceVisible { SubscriptionView() }
            case .settings:
                SettingsView()
            }
        }
    }

    private var todayPage: some View {
        TodayAccessContent(
            needsCheck: shouldShowInitialAccessCheck,
            mayRetain: store.authService.isAuthenticated && store.authService.currentUser != nil
                && store.mayKeepTodayMounted(during: billing.workspaceAccess,
                    warmBillingRead: billing.isRecheckingPreviouslyAllowedWorkspace, revision: billing.workspaceAccessRefreshRevision)
        ) {
            HomeDashboardView()
                .onAppear { WorkspaceAccessRefreshDiagnostics.record("today=appeared") }
                .onDisappear { WorkspaceAccessRefreshDiagnostics.record("today=disappeared") }
        }
        .id("\(store.workspaceSessionIdentity):\(store.selectedWorkspaceId)")
    }

    #if DEBUG
    private enum AppStoreScreenshotRouteApplicationResult {
        case waiting(AppStoreScreenshotRouteReadinessPolicy.MissingRequirement)
        case applied
        case failed(String)
    }

    private var requestedAppStoreScreenshotRoute: AppStoreScreenshotRoute? {
        // The preview has one deterministic opening regardless of any stale or
        // conflicting screenshot route supplied by a capture command.
        appStorePreviewMode == .iPhone ? .today : appStoreScreenshotRoute
    }

    private func prepareAppStoreCaptureIfNeeded() async {
        guard let requestedRoute = requestedAppStoreScreenshotRoute,
              !didApplyAppStoreScreenshotRoute,
              appStoreScreenshotRouteTerminalFailure == nil,
              !isPreparingAppStoreScreenshotRoute
        else { return }

        isPreparingAppStoreScreenshotRoute = true
        defer { isPreparingAppStoreScreenshotRoute = false }

        // Demo authentication, access resolution, workspace selection, and
        // seeded records can each complete after AppShell's initial task. Both
        // still captures and the preview therefore share this bounded wait.
        var lastMissingRequirement: AppStoreScreenshotRouteReadinessPolicy.MissingRequirement?
        for attempt in 1...AppStoreScreenshotRouteReadinessPolicy.maximumAttempts {
            guard !Task.isCancelled else { return }
            switch await applyAppStoreScreenshotRouteIfNeeded() {
            case .applied:
                Self.appStoreCaptureLogger.debug(
                    "Applied App Store capture route \(requestedRoute.rawValue, privacy: .public) after \(attempt) readiness attempt(s)."
                )
                if appStorePreviewMode == .iPhone {
                    await playAppStorePreviewIfNeeded()
                }
                return
            case let .waiting(requirement):
                lastMissingRequirement = requirement
            case let .failed(message):
                appStoreScreenshotRouteTerminalFailure = message
                Self.appStoreCaptureLogger.error(
                    "App Store capture route \(requestedRoute.rawValue, privacy: .public) failed: \(message, privacy: .public)"
                )
                return
            }

            guard attempt < AppStoreScreenshotRouteReadinessPolicy.maximumAttempts else { break }
            try? await Task.sleep(
                for: .milliseconds(AppStoreScreenshotRouteReadinessPolicy.retryDelayMilliseconds)
            )
        }

        let blocker = lastMissingRequirement?.rawValue ?? "unknown readiness requirement"
        let message = "Timed out waiting for \(blocker)."
        appStoreScreenshotRouteTerminalFailure = message
        Self.appStoreCaptureLogger.error(
            "App Store capture route \(requestedRoute.rawValue, privacy: .public) timed out after \(AppStoreScreenshotRouteReadinessPolicy.maximumAttempts) attempts; last blocker: \(blocker, privacy: .public)."
        )
    }

    private func applyAppStoreScreenshotRouteIfNeeded() async -> AppStoreScreenshotRouteApplicationResult {
        guard let requestedRoute = requestedAppStoreScreenshotRoute else {
            return .failed("No capture route was requested.")
        }
        guard !didApplyAppStoreScreenshotRoute else { return .applied }
        guard !isApplyingAppStoreScreenshotRoute else { return .waiting(.workspaceLoad) }

        isApplyingAppStoreScreenshotRoute = true
        defer { isApplyingAppStoreScreenshotRoute = false }

        let demoWorkspace = await store.appStoreScreenshotOwnedDemoWorkspace()
        let captureBoards = await store.appStoreScreenshotBoards(workspaceID: demoWorkspace?.id ?? store.selectedWorkspaceId)
        let productLaunchBoard = captureBoards.first(where: {
            ($0.workspaceId == nil || $0.workspaceId == demoWorkspace?.id)
                && $0.name.localizedCaseInsensitiveCompare(AppStoreScreenshotRoute.productLaunchBoardName) == .orderedSame
        })
        let representativeTask = productLaunchBoard.flatMap { board in
            store.tasks.first(where: {
                $0.boardId == board.id
                    && $0.title.localizedCaseInsensitiveCompare(AppStoreScreenshotRoute.representativeTaskTitle) == .orderedSame
            })
        }
        let readiness = AppStoreScreenshotRouteReadinessPolicy.missingRequirement(
            for: requestedRoute,
            snapshot: .init(
                isAuthenticated: store.isAuthenticated,
                hasWorkspaceAccess: workspaceAccessPresentation == .available,
                isWorkspaceLoading: store.isLoading,
                hasDemoWorkspace: demoWorkspace != nil,
                isDemoWorkspaceSelected: demoWorkspace?.id == store.selectedWorkspaceId,
                hasProductLaunchBoard: productLaunchBoard != nil,
                hasRepresentativeTask: representativeTask != nil
            )
        )

        if readiness == .demoWorkspaceSelection, let demoWorkspace {
            await store.selectWorkspace(demoWorkspace)
            return .waiting(store.isLoading ? .workspaceLoad : .demoWorkspaceSelection)
        }
        if let readiness {
            return .waiting(readiness)
        }

        // Readiness was checked before any navigation or presentation state is
        // mutated. From here, execute the requested route exactly once.

        switch requestedRoute {
        case .today:
            appStoreScreenshotBoardID = nil
            route(to: .today)
        case .boards:
            appStoreScreenshotBoardID = nil
            route(to: .boards)
        case .myPlate:
            appStoreScreenshotBoardID = nil
            route(to: .plate)
        case .calendar:
            appStoreScreenshotBoardID = nil
            route(to: .calendar)
        case .kora:
            guard let board = productLaunchBoard else {
                return .failed("The Product Launch board disappeared after readiness completed.")
            }
            appStoreScreenshotBoardID = nil
            billing.apply(overview: AppStoreScreenshotKoraFixture.billingOverview)
            kora.viewModel.startNewChat()
            kora.viewModel.selectedBoardId = board.id
            kora.viewModel.messages = AppStoreScreenshotKoraFixture.messages
            if usesSidebarNavigation {
                route(to: .ai)
            } else {
                kora.present(boardId: board.id)
            }
        case .productLaunch, .taskDetails:
            guard let board = productLaunchBoard else {
                return .failed("The Product Launch board disappeared after readiness completed.")
            }
            store.selectedBoardId = board.id
            if usesSidebarNavigation {
                splitNavigation.openBoard(board.id)
            } else {
                appStoreScreenshotBoardID = board.id
                phoneTab = .boards
            }

            if requestedRoute == .taskDetails {
                guard let task = representativeTask else {
                    return .failed("The representative task disappeared after readiness completed.")
                }
                await store.openTask(task)
                guard store.isTaskEditorPresented else {
                    return .failed("The representative task editor could not be presented.")
                }
            }
        }

        didApplyAppStoreScreenshotRoute = true
        return .applied
    }

    private func playAppStorePreviewIfNeeded() async {
        guard appStorePreviewMode == .iPhone, didApplyAppStoreScreenshotRoute, !didStartAppStorePreview else { return }
        let captureBoards = await store.appStoreScreenshotBoards(workspaceID: store.selectedWorkspaceId)
        guard appStorePreviewMode == .iPhone,
              platform.deviceClass == .phone,
              didApplyAppStoreScreenshotRoute,
              !didStartAppStorePreview,
              store.isAuthenticated,
              workspaceAccessPresentation == .available,
              let board = captureBoards.first(where: {
                  $0.name.localizedCaseInsensitiveCompare(AppStoreScreenshotRoute.productLaunchBoardName) == .orderedSame
              }),
              let task = store.tasks.first(where: {
                  $0.boardId == board.id
                      && $0.title.localizedCaseInsensitiveCompare(AppStoreScreenshotRoute.representativeTaskTitle) == .orderedSame
              })
        else {
            return
        }

        didStartAppStorePreview = true

        // Normalize every mutable presentation owner before recording begins.
        // This also makes repeated captures deterministic after a task-details
        // or board screenshot route was used in the preceding app launch.
        store.closeTaskEditor()
        appStoreScreenshotBoardID = nil
        phoneTab = .today
        splitNavigation.selectPage(.today)

        do {
            // The opening pause gives the recorder a stable Today frame. All
            // later changes use the app's normal navigation and presentation
            // owners, so every recorded frame is genuine shipping UI.
            try await Task.sleep(for: .seconds(3))
            try Task.checkCancellation()

            store.selectedBoardId = board.id
            appStoreScreenshotBoardID = board.id
            phoneTab = .boards

            try await Task.sleep(for: .seconds(5))
            try Task.checkCancellation()

            await store.openTask(task)
            guard store.isTaskEditorPresented else { return }

            try await Task.sleep(for: .seconds(5))
            try Task.checkCancellation()

            store.closeTaskEditor()
            try await Task.sleep(for: .milliseconds(800))
            try Task.checkCancellation()

            appStoreScreenshotBoardID = nil
            phoneTab = .plate

            try await Task.sleep(for: .seconds(3.5))
            try Task.checkCancellation()

            phoneTab = .calendar

            try await Task.sleep(for: .seconds(3.5))
            try Task.checkCancellation()

            phoneTab = .today
        } catch is CancellationError {
            store.closeTaskEditor()
        } catch {
            store.closeTaskEditor()
        }
    }
    #endif
}

private struct AppSidebarView: View {
    var pages: [AppPage]
    @Binding var selection: AppPage
    var workspaceSelectionIsEnabled: Bool
    var refresh: () async -> Void

    private var optionalSelection: Binding<AppPage?> {
        Binding(
            get: { selection },
            set: { newValue in
                if let newValue {
                    selection = newValue
                }
            }
        )
    }

    var body: some View {
        sidebarContent
            .navigationTitle("Kanban Tasker")
            .toolbar {
                Button {
                    Task {
                        await refresh()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh account and workspace access")
            }
    }

    @ViewBuilder
    private var sidebarContent: some View {
        #if os(macOS)
        List(selection: optionalSelection) {
            sidebarPages
        }
        // Keep the native sidebar scroll view connected to the toolbar's safe
        // area. A sibling header above List causes a separate dark separator
        // in full screen. The inset keeps workspace controls pinned without
        // replacing native scrolling, selection, or toolbar behavior.
        .safeAreaInset(edge: .top, spacing: 0) {
            SidebarBrandHeader(workspaceSelectionIsEnabled: workspaceSelectionIsEnabled)
                .padding(.top, 12)
                .padding(.bottom, 10)
        }
        #else
        List(selection: optionalSelection) {
            SidebarBrandHeader(workspaceSelectionIsEnabled: workspaceSelectionIsEnabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 10, trailing: 0))
                .listRowSeparator(.hidden)

            sidebarPages
        }
        #endif
    }

    private var sidebarPages: some View {
        ForEach(pages) { page in
            SidebarPageLabel(page: page)
                .tag(page)
        }
    }
}

private struct SidebarPageLabel: View {
    var page: AppPage

    var body: some View {
        Label {
            Text(page.rawValue)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: page.icon)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
    }
}

private struct SidebarBrandHeader: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var workspaceSelectionIsEnabled: Bool

    private var workspaceCountLabel: String {
        if store.usesBoundedDiscoveryCatalogs {
            guard let count = store.workspaceDiscovery.counts?.activeCount else { return "Workspaces" }
            return count == 1 ? "1 workspace" : "\(count) workspaces"
        }
        return store.workspaces.count == 1 ? "1 workspace" : "\(store.workspaces.count) workspaces"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                BrandLogoView(size: 42, showsShadow: true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Kanban Tasker")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(workspaceCountLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            WorkspaceSwitcherButton(showsCounts: true)
                .frame(maxWidth: .infinity)
                .disabled(!workspaceSelectionIsEnabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }
}

private struct TaskEditorPresenter: ViewModifier {
    var store: WorkspaceStore
    var platform: KTPlatformContext

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .sheet(isPresented: Binding(
                get: { store.isTaskEditorPresented && platform.deviceClass == .tablet },
                set: { if !$0 { store.closeTaskEditor() } }
            )) {
                TaskEditorView(presentationMode: store.taskEditorPresentationMode)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            .fullScreenCover(isPresented: Binding(
                get: { store.isTaskEditorPresented && platform.deviceClass == .phone },
                set: { if !$0 { store.closeTaskEditor() } }
            )) {
                TaskEditorView(presentationMode: store.taskEditorPresentationMode)
            }
        #else
        content
            .sheet(isPresented: Binding(
                get: { store.isTaskEditorPresented },
                set: { if !$0 { store.closeTaskEditor() } }
            )) {
                TaskEditorView(presentationMode: store.taskEditorPresentationMode)
                    .ktAdaptiveSheetSizing(
                        minimumWidth: 660,
                        idealWidth: 760,
                        maximumWidth: 920,
                        minimumHeight: 680,
                        idealHeight: 780,
                        maximumHeight: 900
                    )
            }
        #endif
    }
}

struct MoreView: View {
    @Binding var path: NavigationPath
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    let workspaceAccessPresentation: HostedWorkspaceAccessPresentation
    var onBillingAccessChanged: () async -> Void

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if workspaceAccessPresentation.showsSubscriptionActions, billing.managedPurchaseControlsVisible {
                    Section {
                        NavigationLink(value: AppPage.subscribe) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("View plans")
                                        .font(.headline)
                                    Text("Review plan options and restore purchases.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "crown")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                Section {
                    NavigationLink(value: MoreWorkspaceDestination.workspaces) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Workspaces")
                                Text(store.selectedWorkspaceName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "building.2.crop.circle")
                        }
                    }
                }
                NavigationLink(value: AppPage.lists) {
                    Label("Lists", systemImage: "list.bullet.rectangle")
                }
                NavigationLink(value: AppPage.scheduler) {
                    Label("Scheduler", systemImage: "calendar.badge.clock")
                }
                NavigationLink(value: AppPage.ai) {
                    Label("AI Assistant", systemImage: "sparkles")
                }
                NavigationLink(value: AppPage.tags) {
                    Label("Tags", systemImage: "tag")
                }
                if billing.commerceVisible {
                    NavigationLink(value: AppPage.subscribe) {
                        Label("Plans & Billing", systemImage: "crown")
                    }
                }
                NavigationLink(value: AppPage.settings) {
                    Label("Settings & Account", systemImage: "gearshape")
                }
            }
            .navigationTitle("More")
            .navigationDestination(for: MoreWorkspaceDestination.self) { _ in
                lockedDestination { WorkspacesView(usesExistingNavigation: true) }
            }
            .navigationDestination(for: AppPage.self) { page in
                switch page {
                case .lists:
                    lockedDestination { ListsView(usesExistingNavigation: true) }
                case .scheduler:
                    lockedDestination { SchedulerView(usesExistingNavigation: true) }
                case .ai:
                    lockedDestination { AiAssistantView(usesExistingNavigation: true) }
                case .tags:
                    lockedDestination { TagsView(usesExistingNavigation: true) }
                case .subscribe:
                    if billing.commerceVisible { SubscriptionView() }
                case .microsoftTodo:
                    MicrosoftTodoView()
                default:
                    SettingsView(usesExistingNavigation: true)
                }
            }
        }
    }

    @ViewBuilder
    private func lockedDestination<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if workspaceAccessPresentation.blocksWorkspaceContent {
            WorkspaceAccessGateView(
                presentation: workspaceAccessPresentation,
                usesExistingNavigation: true,
                onBillingAccessChanged: onBillingAccessChanged
            )
        } else if workspaceAccessPresentation.isChecking {
            WorkspaceAccessCheckingView()
        } else {
            content()
        }
    }
}

private struct WorkspaceAccessGateView: View {
    @Environment(BillingStore.self) private var billing
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(\.ktPlatformContext) private var platform
    let presentation: HostedWorkspaceAccessPresentation
    var usesExistingNavigation = false
    var onBillingAccessChanged: () async -> Void
    @State private var isRestoring = false

    private var isPhone: Bool {
        platform.deviceClass == .phone
    }

    var body: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            gateLayout
            .ktInlineNavigationTitle()
        }
        .onChange(of: billing.subscriptionState) { _, state in
            guard subscriptionPresentation.isPresenting(.workspaceGate),
                  state.isActive
            else {
                return
            }
            Task { await onBillingAccessChanged() }
        }
    }

    @ViewBuilder
    private var gateLayout: some View {
        if isPhone {
            ScrollView {
                gateContent
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, KTDesign.scrollBottomPadding)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
        } else {
            GeometryReader { proxy in
                ScrollView {
                    gateContent
                        .frame(maxWidth: 700, alignment: .leading)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 28)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: proxy.size.height, alignment: .center)
                }
                .background(Color.ktGroupedBackground.ignoresSafeArea())
            }
        }
    }

    private var gateContent: some View {
        VStack(alignment: .leading, spacing: 22) {
            ScreenHeader(
                title: "Workspace access",
                subtitle: presentation.isTemporarilyUnavailable ? "Temporarily unavailable" : "Plan check"
            )

            if presentation == .workspaceLimitReached {
                WorkspaceLimitNotice()
            } else {
                accessActions
            }
        }
    }

    private var accessActions: some View {
        VStack(alignment: .leading, spacing: 20) {
            headerCard
            if presentation.showsSubscriptionActions && AppConfiguration.independent {
                Text("Contact the server operator about workspace access. Try again after your access changes.")
                    .foregroundStyle(.secondary)
                if let url = OperatorServiceLinks.current.support {
                    Link("Contact support", destination: url)
                }
                retryButton
            } else if presentation.showsSubscriptionActions && billing.managedPurchaseControlsVisible {
                benefitGrid
                subscriptionActionButtons
                subscriptionStatusText
            } else if presentation.isTemporarilyUnavailable {
                retryButton
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 16) {
                if presentation.isTemporarilyUnavailable {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .frame(width: 62, height: 62)
                        .background(Color.orange.opacity(0.13), in: Circle())
                } else {
                    BrandLogoView(size: 62, showsShadow: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(gateTitle)
                        .font(.title2.weight(.bold))
                    Text(gateMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    presentation.isTemporarilyUnavailable
                        ? Color.orange.opacity(0.35)
                        : Color.secondary.opacity(0.22),
                    lineWidth: 1
                )
        }
    }

    private var gateTitle: String {
        switch presentation {
        case .available, .checking:
            return "Workspace access"
        case .subscriptionRequired:
            return "Workspace access unavailable"
        case .billingUnavailable:
            return "Billing temporarily unavailable"
        case .workspaceUnavailable:
            return "Workspace temporarily unavailable"
        case .workspaceLimitReached:
            return BillingFeatureGate(featureKey: "max_workspaces").title
        }
    }

    private var gateMessage: String {
        switch presentation {
        case .available:
            return "Your workspace is available."
        case .checking:
            return "Kanban is checking workspace access."
        case .workspaceLimitReached:
            return BillingFeatureGate(featureKey: "max_workspaces").message
        case .subscriptionRequired where AppConfiguration.independent:
            return "This account does not have workspace access on this server."
        case .subscriptionRequired(let message),
             .billingUnavailable(let message),
             .workspaceUnavailable(let message):
            return message
        }
    }

    private var benefitGrid: some View {
        VStack(spacing: 10) {
            gateBenefit("Workspaces and boards", icon: "rectangle.3.group", tint: .blue)
            gateBenefit("Lists, tasks, and checklists", icon: "checklist", tint: .green)
            gateBenefit("Personal features and AI credits", icon: "sparkles", tint: .purple)
        }
    }

    private func gateBenefit(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.headline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.14), in: Circle())
            Text(title)
                .font(.subheadline.weight(.semibold))
            Spacer()
        }
        .padding(14)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var subscriptionActionButtons: some View {
        VStack(spacing: 12) {
            Button {
                subscriptionPresentation.present(.workspaceGate, commerceVisible: billing.commerceVisible)
            } label: {
                Label("View plans", systemImage: "crown")
                    .font(.headline.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!billing.isEnabled || billing.isPerformingStoreKitOperation)

            if billing.canRestoreAppStorePurchases {
                Button {
                    Task { await restorePurchases() }
                } label: {
                    if isRestoring || billing.isRestoring {
                        Label("Restoring purchases", systemImage: "hourglass")
                            .frame(maxWidth: .infinity)
                    } else {
                        Label("Restore Purchases", systemImage: "arrow.clockwise.circle")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isRestoring || billing.isPerformingStoreKitOperation)
            }
        }
    }

    @ViewBuilder
    private var subscriptionStatusText: some View {
        if !billing.isEnabled {
            Text("Billing is disabled in this build. Use Settings to check the current app configuration.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if billing.isComplimentaryAccess {
            Text("Personal is active through complimentary review access. No App Store restore is needed.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if let statusMessage = billing.statusMessage {
            Text(statusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if isRestoring || billing.isRestoring {
            Text("Checking App Store purchases and refreshing workspace access...")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Text("Already upgraded through the App Store? Restore purchases to reconnect Personal on this device.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var retryButton: some View {
        Button {
            Task { await onBillingAccessChanged() }
        } label: {
            Label("Try Again", systemImage: "arrow.clockwise")
                .font(.headline.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private func restorePurchases() async {
        guard !billing.isPerformingStoreKitOperation else { return }
        isRestoring = true
        defer { isRestoring = false }
        await billing.restorePurchases()
        await onBillingAccessChanged()
    }
}

/// Keep the same SwiftUI branch (and its agenda task and scroll position)
/// during a background read. A cold or newly scoped page must wait for access.
struct TodayAccessContent<Dashboard: View>: View {
    let needsCheck: Bool
    let mayRetain: Bool
    @ViewBuilder var dashboard: () -> Dashboard
    @State private var dashboardIsMounted = false

    var body: some View {
        if needsCheck && !(mayRetain && dashboardIsMounted) {
            WorkspaceAccessCheckingView()
        } else {
            dashboard()
                .disabled(needsCheck)
                .onAppear { dashboardIsMounted = true }
                .onDisappear { dashboardIsMounted = false }
        }
    }
}

struct WorkspaceAccessCheckingView: View {
    @Environment(\.ktPlatformContext) private var platform
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isPhone: Bool {
        platform.deviceClass == .phone
    }

    var body: some View {
        NavigationStack {
            checkingLayout
            .ktInlineNavigationTitle()
        }
    }

    @ViewBuilder
    private var checkingLayout: some View {
        if isPhone {
            ScrollView {
                checkingContent
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, KTDesign.scrollBottomPadding)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
        } else {
            GeometryReader { proxy in
                ScrollView {
                    checkingContent
                        .frame(maxWidth: 700, alignment: .leading)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 28)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: proxy.size.height, alignment: .center)
                }
                .background(Color.ktGroupedBackground.ignoresSafeArea())
            }
        }
    }

    private var checkingContent: some View {
        VStack(alignment: .leading, spacing: 22) {
            ScreenHeader(title: "Workspace access", subtitle: "Plan check")

            VStack(alignment: .leading, spacing: 18) {
                checkingStatus
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
    }

    @ViewBuilder
    private var checkingStatus: some View {
        if !isPhone, dynamicTypeSize.isAccessibilitySize {
            // Preserve the iPhone baseline. In a narrow tablet/desktop detail,
            // large text needs the full row rather than competing with a spinner.
            VStack(alignment: .leading, spacing: 14) {
                ProgressView().controlSize(.large)
                checkingMessage.fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 14) {
                ProgressView().controlSize(.large)
                checkingMessage
            }
        }
    }

    private var checkingMessage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Checking workspace access")
                .font(.title3.weight(.semibold))
            Text("Confirming workspace access with Kanban.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}
