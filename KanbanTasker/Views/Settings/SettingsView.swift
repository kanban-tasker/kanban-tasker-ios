import SwiftUI
import StoreKit
import AuthenticationServices

struct SettingsNavigationState: Equatable {
    var path: [AppPage]

    static var phoneImportPath: [AppPage] { [.settings, .microsoftTodo] }

    init(restoring destination: AppPage? = nil) {
        path = destination == .microsoftTodo ? [.microsoftTodo] : []
    }
}

struct ImportIntegrationsSection: View {
    var body: some View {
        Section {
            NavigationLink(value: AppPage.microsoftTodo) {
                Label("Import from Microsoft To Do (Beta)", systemImage: "checklist")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("settings-import-microsoft-todo")
        } header: {
            Text("Import & integrations")
        } footer: {
            Text("Bring selected tasks into your Kanban boards. Imported tasks are independent copies, not an ongoing sync.\n\nImport is included with Personal. You can also manage an existing connection here.")
        }
    }
}

struct FeedbackSettingsPresentation {
    let updatesURL: URL?
    let footer: LocalizedStringResource

    init(links: ManagedServiceLinks? = .current) {
        updatesURL = links?.updates
        footer = links == nil
            ? "Feedback goes to your server operator."
            : "Send product feedback to Kanban Tasker support or follow app updates."
    }
}

struct SourceCodeLink: View {
    static let repositoryURL = URL(string: "https://github.com/kanban-tasker/kanban-tasker-ios")!

    var body: some View {
        Link(destination: Self.repositoryURL) {
            Label("View source code on GitHub", systemImage: "arrow.up.right.square")
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44, alignment: .leading)
        }
    }
}

struct SettingsView: View {
    @State private var navigation: SettingsNavigationState
    private let usesExistingNavigation: Bool

    init(initialDestination: AppPage? = nil, usesExistingNavigation: Bool = false) {
        self.usesExistingNavigation = usesExistingNavigation
        _navigation = State(initialValue: SettingsNavigationState(restoring: initialDestination))
    }
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceAccessRefreshCoordinator.self) private var workspaceAccessRefreshCoordinator
    @Environment(PushNotificationManager.self) private var pushNotifications
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(\.openURL) private var openURL
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var apiBaseURL = AppConfiguration.current.apiBaseURL.absoluteString
    @State private var localUser = AppConfiguration.current.localDevUser
    @State private var authMode = AppConfiguration.current.authMode
    @State private var isManagingSubscriptions = false
    @State private var authUser: KanbanAuthUser?
    @State private var identityMessage: SettingsNotice?
    @State private var billingContactMessage: SettingsNotice?
    @State private var isIdentityBusy = false
    @State private var isBillingContactBusy = false
    @State private var isBillingEmailPickerPresented = false
    @State private var isAccountDeletionPresented = false
    @State private var isFeedbackSheetPresented = false
    @State private var pendingIdentityUnlink: UserIdentity?
    @State private var feedbackToastMessage: String?
    @State private var feedbackToastDismissTask: Task<Void, Never>?
    @State private var selectedBillingEmail = ""

    private var workspaceAccessPresentation: HostedWorkspaceAccessPresentation {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled,
            billingAccess: billing.workspaceAccess,
            billingIssue: billing.billingAvailabilityIssue,
            accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
            billingRevision: billing.workspaceAccessRefreshRevision
        ).presentation
    }

    var body: some View {
        Group {
            if usesExistingNavigation {
                settingsPresentation
            } else {
                NavigationStack(path: $navigation.path) {
                    settingsPresentation
                        .navigationDestination(for: AppPage.self) { destination in
                            if destination == .microsoftTodo { MicrosoftTodoView() }
                        }
                }
            }
        }
    }

    private var settingsPresentation: some View {
        settingsContent
            .navigationTitle("Settings")
            .overlay(alignment: .bottom) {
                if let feedbackToastMessage {
                    Label(feedbackToastMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 22)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .onAppear {
                apiBaseURL = store.configuration.apiBaseURL.absoluteString
                localUser = store.configuration.localDevUser
                authMode = store.configuration.authMode
                authUser = store.authService.currentUser
            }
            .task {
                await refreshAccount()
                if billing.commerceVisible {
                    await retryWorkspaceAccess(force: false)
                }
                #if os(iOS)
                if workspaceAccessPresentation == .available {
                    await pushNotifications.bootstrapIfPossible(isSignedIn: store.isSignedIn)
                }
                #endif
            }
            .sheet(isPresented: $isBillingEmailPickerPresented) {
                BillingEmailPicker(
                    options: verifiedBillingEmailOptions,
                    selectedEmail: $selectedBillingEmail,
                    isBusy: isBillingContactBusy,
                    onCancel: { isBillingEmailPickerPresented = false },
                    onSave: { Task { await saveBillingEmail() } }
                )
            }
            .sheet(isPresented: $isAccountDeletionPresented) {
                AccountDeletionSheet(
                    authUser: authUser,
                    onDeleted: { message in
                        await store.handleAccountDeleted(message: message)
                    },
                    onSessionExpired: {
                        await store.handleSessionExpired()
                    }
                )
            }
            .sheet(isPresented: $isFeedbackSheetPresented) {
                SendFeedbackSheet(
                    api: store.api,
                    workspaceId: FeedbackClientMetadata.workspaceId(store.selectedWorkspaceId),
                    accountEmail: authUser?.signInEmail ?? store.authService.accountName
                ) {
                    showFeedbackToast("Thanks, feedback sent.")
                }
            }
            .ktManageSubscriptionsSheet(isPresented: $isManagingSubscriptions)
            .task(id: "\(store.hostedTagOwnerIdentity ?? "local"):\(store.selectedWorkspaceId):\(store.tagMetadataRevision)") {
                if store.usesBoundedDiscoveryCatalogs { await store.refreshHostedTagCount() }
            }
            .task(id: "\(store.aiBoardScopeIdentity ?? "local"):\(store.discoveryMutationRevision)") {
                await store.loadHostedBoardCount()
            }
            .task(id: "\(store.hostedTaskCountIdentity ?? "local"):\(store.taskDataRevision)") {
                await store.loadHostedTaskCount()
            }
    }

    @ViewBuilder
    private var settingsContent: some View {
        #if os(macOS)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                desktopSection { accountSection }
                if !AppConfiguration.independent { desktopSection { signInMethodsSection } }
                desktopSection { workspaceSection }
                if !AppConfiguration.independent { desktopSection { ImportIntegrationsSection() } }
                if billing.commerceVisible { desktopSection { billingSection } }
                if billing.commerceVisible { desktopSection { billingContactSection } }
                desktopSection { developerSection }
                desktopSection { feedbackUpdatesSection }
                desktopSection { aboutSection }
                desktopSection { dangerZoneSection }
            }
            .frame(maxWidth: 880)
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .background(Color.ktGroupedBackground)
        #else
        Form {
            accountSection
            if !AppConfiguration.independent { signInMethodsSection }
            workspaceSection
            if !AppConfiguration.independent { ImportIntegrationsSection() }
            notificationSection
            if billing.commerceVisible { billingSection }
            if billing.commerceVisible { billingContactSection }
            developerSection
            feedbackUpdatesSection
            aboutSection
            dangerZoneSection
        }
        #endif
    }

    #if os(macOS)
    private func desktopSection<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        KTDesktopSectionSurface(content: content)
    }
    #endif

    private var accountSection: some View {
        Section("Account") {
            HStack(spacing: 12) {
                BrandLogoView(size: 42, showsShadow: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Kanban Tasker")
                        .font(.headline)
                    Text("Professional workspace")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            LabeledContent("Signed in as", value: authUser?.signInEmail ?? store.authService.accountName)
            if let authUser {
                LabeledContent("Account", value: authUser.displayName)
            }
            Button("Refresh account") {
                Task {
                    await refreshAccount()
                    await refreshAnnouncementsIfSignedIn()
                }
            }
            if !workspaceAccessPresentation.blocksWorkspaceContent {
                Button("Refresh workspace") {
                    Task {
                        guard workspaceAccessPresentation == .available else { return }
                        await store.refresh()
                        await refreshAnnouncementsIfSignedIn()
                    }
                }
                .disabled(workspaceAccessPresentation != .available)
            }
            Button("Sign out", role: .destructive) {
                Task { await store.signOut() }
            }
        }
    }

    private var signInMethodsSection: some View {
        Section {
            if let message = identityMessage {
                NoticeRow(message)
            }
            if let identities = authUser?.identities, !identities.isEmpty {
                ForEach(identities) { identity in
                    HStack(spacing: 12) {
                        Image(systemName: identity.provider.lowercased() == "apple" ? "apple.logo" : "person.crop.circle.badge.checkmark")
                            .foregroundStyle(.blue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(identity.providerDisplayName)
                                    .font(.headline)
                                if identity.id == authUser?.currentIdentityId {
                                    Text("Current session")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.blue.opacity(0.15), in: Capsule())
                                }
                            }
                            Text(identity.displayEmail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("Unlink", role: .destructive) {
                            pendingIdentityUnlink = identity
                        }
                        .disabled(isIdentityBusy || identities.count <= 1)
                        .confirmationDialog(
                            "Verify identity removal",
                            isPresented: identityUnlinkDialogBinding(for: identity),
                            titleVisibility: .visible,
                            presenting: pendingIdentityUnlink
                        ) { pendingIdentity in
                            ForEach(survivingIdentities(for: pendingIdentity)) { survivingIdentity in
                                Button("Verify with \(survivingIdentity.providerDisplayName) (\(survivingIdentity.displayEmail))") {
                                    pendingIdentityUnlink = nil
                                    Task { await unlink(pendingIdentity, verifyingWith: survivingIdentity) }
                                }
                            }
                            Button("Cancel", role: .cancel) {
                                pendingIdentityUnlink = nil
                            }
                        } message: { _ in
                            Text("Devices signed in through the removed identity will be signed out. Choose a linked identity that will remain on the account.")
                        }
                    }
                }
            } else {
                Text("Linked sign-in methods appear here after signing in with Microsoft, Apple, or Google.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                IdentityLinkActionRow(
                    title: "Link Microsoft",
                    systemImage: "person.crop.circle.badge.checkmark",
                    isDisabled: isIdentityBusy
                ) {
                    Task { await linkMicrosoft() }
                }

                Divider()
                    .padding(.leading, 58)

                IdentityLinkActionRow(
                    title: "Link Apple",
                    systemImage: "apple.logo",
                    isDisabled: isIdentityBusy
                ) {
                    Task { await linkApple() }
                }

                if store.configuration.googleSignInEnabled {
                    Divider()
                        .padding(.leading, 58)

                    IdentityLinkActionRow(
                        title: "Link Google",
                        systemImage: "g.circle",
                        isDisabled: isIdentityBusy
                    ) {
                        Task { await linkGoogle() }
                    }
                }
            }
        } header: {
            Text("Sign-in methods")
        } footer: {
            Text("Add another provider before removing the current one.")
        }
    }

    private var billingContactSection: some View {
        Section {
            if let message = billingContactMessage {
                NoticeRow(message)
            }
            LabeledContent("Billing email", value: authUser?.billingContactEmail ?? "Not set")
            Text("Used for receipts and billing notices. It does not control account access.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let authUser, let billingEmail = authUser.billingEmail?.nilIfBlank, !verifiedBillingEmailOptions.contains(where: { $0.caseInsensitiveCompare(billingEmail) == .orderedSame }) {
                Text("This saved billing email is not currently a linked sign-in email. It can still receive receipts, or you can choose a verified linked email.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Button("Change billing email") {
                selectedBillingEmail = authUser?.billingContactEmail ?? verifiedBillingEmailOptions.first ?? ""
                isBillingEmailPickerPresented = true
            }
            .disabled(verifiedBillingEmailOptions.isEmpty || isBillingContactBusy)
        } header: {
            Text("Billing contact")
        }
    }

    @ViewBuilder
    private var workspaceSection: some View {
        Section {
            switch workspaceAccessPresentation {
            case .available:
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.selectedWorkspaceName)
                            .font(.headline)
                        if let workspace = store.selectedWorkspace {
                            Text("\(CountLabelText.workspaceContents(boards: workspace.boardCount, lists: workspace.listCount)) · \(workspace.role)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    WorkspaceSwitcherButton()
                }
                NavigationLink {
                    WorkspacesView()
                } label: {
                    Label("Manage Workspaces", systemImage: "building.2.crop.circle")
                }
                Toggle(isOn: Binding(
                    get: { store.showAgendaAcrossWorkspaces },
                    set: { store.setShowAgendaAcrossWorkspaces($0) }
                )) {
                    Label("Show agenda across all workspaces", systemImage: "rectangle.stack")
                }
                LabeledContent("Boards", value: store.usesBoundedDiscoveryCatalogs
                    ? store.hostedBoardCount.map(String.init) ?? "Unavailable"
                    : "\(store.boards.count)")
                LabeledContent("Tasks", value: store.usesBoundedDiscoveryCatalogs
                    ? store.hostedTaskCount.map(String.init) ?? "—" : "\(store.tasks.count)")
                LabeledContent("Tags", value: store.usesBoundedDiscoveryCatalogs
                    ? store.hostedTagCount.map(String.init) ?? "Unavailable"
                    : "\(store.tagCatalog.count)")
            case .checking:
                BillingAccessCheckingView(message: "Checking workspace access with Kanban.")
                    .listRowInsets(EdgeInsets())
            case .billingUnavailable(let message):
                BillingUnavailableNotice(message: message) {
                    await retryWorkspaceAccess()
                }
                .listRowInsets(EdgeInsets())
            case .workspaceUnavailable(let message):
                BillingUnavailableNotice(
                    title: "Workspace temporarily unavailable",
                    message: message
                ) {
                    await retryWorkspaceAccess()
                }
                .listRowInsets(EdgeInsets())
            case .workspaceLimitReached:
                WorkspaceLimitNotice()
                    .listRowInsets(EdgeInsets())
            case .subscriptionRequired:
                PersonalRequiredView(featureKey: "workspace_access")
                    .listRowInsets(EdgeInsets())
            }
        } header: {
            Text("Workspace")
        } footer: {
            Text("When enabled, Today, My Plate, Calendar, and Scheduler include tasks and due list items from every workspace. Boards, Lists, and AI remain scoped to the selected workspace.")
        }
    }

    @ViewBuilder
    private var notificationSection: some View {
        #if os(iOS)
        Section {
            Toggle(isOn: Binding(
                get: { pushNotifications.isDueRemindersEnabled },
                set: { enabled in
                    Task { await pushNotifications.setDueRemindersEnabled(enabled) }
                }
            )) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Task due reminders")
                        Text("Get push reminders from Kanban when tasks are due.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "bell.badge")
                }
            }
            .disabled(
                pushNotifications.isWorking
                    || !store.isSignedIn
                    || workspaceAccessPresentation != .available
            )

            if pushNotifications.permissionDenied {
                Button {
                    pushNotifications.openSystemSettings()
                } label: {
                    Label("Enable notifications in iOS Settings", systemImage: "gear")
                }
            }

            if pushNotifications.needsNotificationPermission {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Reminders are enabled for your account. Allow notifications on this device to receive them here.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await pushNotifications.setDueRemindersEnabled(true) }
                    } label: {
                        Label("Allow notifications on this device", systemImage: "bell.badge")
                    }
                    .disabled(
                        pushNotifications.isWorking
                            || workspaceAccessPresentation != .available
                    )
                }
            }

            if let message = pushNotifications.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Kanban schedules cloud reminders for tasks that have due reminder times. This device is registered only after you turn reminders on.")
        }
        #endif
    }

    @ViewBuilder
    private var billingSection: some View {
        if billing.commerceVisible {
            Section("Billing") {
                SettingsBillingContent(
                    workspaceAccessPresentation: workspaceAccessPresentation,
                    isManagingSubscriptions: $isManagingSubscriptions,
                    openBillingPortal: openBillingPortal,
                    retryAccess: { await retryWorkspaceAccess() }
                )
                .listRowSeparator(.hidden)
            }
        }
    }

    private func openBillingPortal() {
        Task {
            guard let returnURL = URL(string: "kanbantasker://billing/portal/return") else { return }
            if let portalURL = await billing.createBillingPortalURL(returnURL: returnURL) {
                await MainActor.run {
                    openURL(portalURL)
                }
            } else if billing.requiresSignIn {
                await store.signOut()
            }
        }
    }

    private var dangerZoneSection: some View {
        Section {
            Button(role: .destructive) {
                isAccountDeletionPresented = true
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Delete account")
                            .font(.body.weight(.medium))
                        Text("Permanently delete your Kanban cloud account and cloud data.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "trash")
                }
            }
        } header: {
            Text("Danger Zone")
        } footer: {
            if AppConfiguration.independent || !billing.commerceVisible {
                Text("Account deletion cannot be undone.")
            } else {
                Text("Account deletion cannot be undone. App Store subscriptions must still be managed through Apple.")
            }
        }
    }

    @ViewBuilder
    private var developerSection: some View {
        #if DEBUG
        if store.configuration.localDevAuthEnabled && AppConfiguration.bundledLocalDevAuthEnabled {
            Section("Developer connection") {
                Picker("Authentication", selection: $authMode) {
                    Text("Local development").tag(AuthMode.localDevelopment)
                    Text("Microsoft").tag(AuthMode.microsoft)
                    Text("Apple").tag(AuthMode.apple)
                    if store.configuration.googleSignInEnabled {
                        Text("Google").tag(AuthMode.google)
                    }
                }
                TextField("API base URL", text: $apiBaseURL)
                    .ktNoAutocapitalization()
                    .ktURLKeyboard()
                TextField("Local dev user", text: $localUser)
                    .ktNoAutocapitalization()
                Button("Apply connection settings") {
                    applyConfiguration()
                }
            }
        }

        Section("Developer") {
            Button {
                Task { await store.seedAppStoreDemoWorkspace() }
            } label: {
                if store.isSeedingAppStoreDemo {
                    Label("Preparing App Store Demo", systemImage: "hourglass")
                } else {
                    Label("Prepare App Store Demo", systemImage: "camera.viewfinder")
                }
            }
            .disabled(
                store.isSeedingAppStoreDemo
                    || store.isSeedingLoadTestData
                    || workspaceAccessPresentation != .available
            )

            if let message = store.appStoreDemoSeedMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await store.seedLoadTestBoard() }
            } label: {
                if store.isSeedingLoadTestData {
                    Label("Seeding load test board", systemImage: "hourglass")
                } else {
                    Label("Seed Load Test Board", systemImage: "square.stack.3d.up")
                }
            }
            .disabled(
                store.isSeedingLoadTestData
                    || store.isSeedingAppStoreDemo
                    || workspaceAccessPresentation != .available
            )

            if let message = store.loadTestSeedMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        #endif
    }

    private var aboutSection: some View {
        Section("About") {
            LabeledContent("Version", value: AppVersionInfo.currentVersionDisplayValue)
            LabeledContent("Build", value: AppVersionInfo.currentBuildDisplayValue)
            SourceCodeLink()
                .accessibilityIdentifier("settings-source-code")
            SoftwareNoticesButton()
            AppLegalLinks()
            if let permission = KoraSharingPermission(store: store) {
                KoraSharingSettingsRow(permission: permission)
            }
            if !AppConfiguration.independent {
                Button {
                    AppReviewService.requestReview()
                } label: {
                    Label("Rate Kanban Tasker", systemImage: "star")
                }

                if let reviewURL = AppReviewService.writeReviewURL(appStoreAppId: store.configuration.appStoreAppId) {
                    Button {
                        openURL(reviewURL)
                    } label: {
                        Label("Write a Review on the App Store", systemImage: "square.and.pencil")
                    }
                }
            }
        }
    }

    private var feedbackUpdatesSection: some View {
        let presentation = FeedbackSettingsPresentation()
        return Section {
            WhatsNewSettingsButton()

            Button {
                isFeedbackSheetPresented = true
            } label: {
                Label("Send feedback", systemImage: "bubble.left.and.bubble.right")
            }

            if let updatesURL = presentation.updatesURL {
                Button {
                    openURL(updatesURL)
                } label: {
                    Label("Follow @KanbanTasker on X", systemImage: "megaphone")
                }
            }
        } header: {
            Text("Feedback & updates")
        } footer: {
            Text(presentation.footer)
        }
    }

    private func showFeedbackToast(_ message: String) {
        feedbackToastDismissTask?.cancel()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
            feedbackToastMessage = message
        }
        feedbackToastDismissTask = Task {
            try? await Task.sleep(for: .seconds(1.7))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                    feedbackToastMessage = nil
                }
            }
        }
    }

    private var verifiedBillingEmailOptions: [String] {
        var seen = Set<String>()
        return (authUser?.identities ?? []).compactMap { identity in
            guard identity.emailVerified, let email = identity.email?.nilIfBlank else { return nil }
            let key = email.lowercased()
            guard !seen.contains(key) else { return nil }
            seen.insert(key)
            return email
        }
    }

    private func retryWorkspaceAccess(force: Bool = true) async {
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        _ = await workspaceAccessRefreshCoordinator.refresh(
            trigger: force ? .explicit : .foreground,
            isSuppressed: !force && billing.isPerformingStoreKitOperation
        ) {
            let didRevalidate = await store.retryHostedWorkspaceAccess(
                billingIsEnabled: billing.isEnabled,
                force: force
            ) {
                await billing.refreshAccountBilling(forceRefresh: force)
                guard billing.overviewState == .current,
                      billing.workspaceAccess == .allowed
                else {
                    return .notAllowed
                }
                return .allowed(revision: billing.workspaceAccessRefreshRevision)
            }
            return didRevalidate
                || (billing.overviewState == .current
                    && billing.workspaceAccess == .requiresPersonal)
                || workspaceAccessPresentation.showsSubscriptionActions
        }
    }

    private func refreshAccount() async {
        do {
            authUser = try await store.authService.refreshUser()
        } catch {
            if store.configuration.authMode != .localDevelopment {
                identityMessage = SettingsNotice(style: .warning, text: APIError.userFacingMessage(for: error))
            }
        }
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    private func linkMicrosoft() async {
        isIdentityBusy = true
        identityMessage = nil
        defer { isIdentityBusy = false }
        do {
            authUser = try await store.authService.linkMicrosoftIdentity()
            identityMessage = SettingsNotice(style: .success, text: "Microsoft sign-in linked.")
        } catch {
            guard !WorkspaceStore.isCancellation(error) else { return }
            identityMessage = SettingsNotice(style: .warning, text: identityErrorMessage(error))
        }
    }

    private func linkApple() async {
        isIdentityBusy = true
        identityMessage = nil
        defer { isIdentityBusy = false }
        do {
            let returnURL = URL(string: "kanbantasker://auth/apple-link")!
            let response = try await store.authService.startAppleIdentityLink(returnURL: returnURL)
            guard let authorizeURL = URL(string: response.authorizeUrl) else { throw APIError.invalidURL }
            let callback = try await webAuthenticationSession.authenticate(
                using: authorizeURL,
                callback: .customScheme("kanbantasker"),
                preferredBrowserSession: .shared,
                additionalHeaderFields: [:]
            )
            if let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
               let errorCode = components.queryItems?.first(where: { $0.name == "appleLinkError" })?.value {
                identityMessage = SettingsNotice(style: .warning, text: appleLinkMessage(errorCode))
                return
            }
            authUser = try await store.authService.refreshUser()
            identityMessage = SettingsNotice(style: .success, text: "Apple sign-in linked.")
        } catch {
            if WebAuthenticationSessionPolicy.isCancellation(error) {
                return
            }
            identityMessage = SettingsNotice(style: .warning, text: identityErrorMessage(error))
        }
    }

    private func survivingIdentities(for identity: UserIdentity) -> [UserIdentity] {
        guard let user = authUser else { return [] }
        return user.identities
            .filter { $0.id != identity.id }
            .sorted { lhs, rhs in
                (lhs.id == user.currentIdentityId ? 1 : 0) > (rhs.id == user.currentIdentityId ? 1 : 0)
            }
    }

    private func linkGoogle() async {
        isIdentityBusy = true
        identityMessage = nil
        defer { isIdentityBusy = false }
        do {
            authUser = try await store.authService.linkGoogleIdentity()
            identityMessage = SettingsNotice(style: .success, text: "Google sign-in linked.")
        } catch {
            guard !WorkspaceStore.isCancellation(error) else { return }
            identityMessage = SettingsNotice(style: .warning, text: identityErrorMessage(error))
        }
    }

    private func identityUnlinkDialogBinding(for identity: UserIdentity) -> Binding<Bool> {
        Binding(
            get: { pendingIdentityUnlink?.id == identity.id },
            set: { isPresented in
                if !isPresented, pendingIdentityUnlink?.id == identity.id {
                    pendingIdentityUnlink = nil
                }
            }
        )
    }

    private func unlink(_ identity: UserIdentity, verifyingWith survivingIdentity: UserIdentity) async {
        isIdentityBusy = true
        identityMessage = nil
        defer { isIdentityBusy = false }
        do {
            guard identity.id != survivingIdentity.id,
                  let verifiedSelection = survivingIdentities(for: identity).first(where: { $0.id == survivingIdentity.id }) else {
                throw AuthError.linkedIdentityUnavailable
            }

            let grant: String
            if verifiedSelection.provider.caseInsensitiveCompare("microsoft") == .orderedSame {
                grant = try await store.authService
                    .reauthorizeIdentityUnlinkWithMicrosoft(identity.id)
                    .reauthorizationGrant
            } else if verifiedSelection.provider.caseInsensitiveCompare("apple") == .orderedSame {
                let returnURL = URL(string: "kanbantasker://auth/identity-unlink")!
                let response = try await store.authService.startAppleIdentityUnlinkReauthorization(identity.id, returnURL: returnURL)
                guard let authorizeURL = URL(string: response.authorizeUrl) else { throw APIError.invalidURL }
                let callback = try await webAuthenticationSession.authenticate(
                    using: authorizeURL,
                    callback: .customScheme("kanbantasker"),
                    preferredBrowserSession: .shared,
                    additionalHeaderFields: [:]
                )
                guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
                      let value = components.queryItems?.first(where: { $0.name == "identityReauthorizationGrant" })?.value,
                      !value.isEmpty else {
                    throw AuthError.linkedIdentityUnavailable
                }
                grant = value
            } else if verifiedSelection.provider.caseInsensitiveCompare("google") == .orderedSame {
                grant = try await store.authService
                    .reauthorizeIdentityUnlinkWithGoogle(identity.id)
                    .reauthorizationGrant
            } else {
                throw AuthError.linkedIdentityUnavailable
            }

            authUser = try await store.authService.unlinkIdentity(identity.id, reauthorizationGrant: grant)
            identityMessage = SettingsNotice(style: .success, text: "Sign-in method removed.")
        } catch {
            guard !WorkspaceStore.isCancellation(error) else { return }
            identityMessage = SettingsNotice(style: .warning, text: identityErrorMessage(error))
        }
    }

    private func saveBillingEmail() async {
        let email = selectedBillingEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        isBillingContactBusy = true
        billingContactMessage = nil
        defer { isBillingContactBusy = false }
        do {
            authUser = try await store.authService.updateBillingContact(email: email)
            isBillingEmailPickerPresented = false
            billingContactMessage = SettingsNotice(style: .success, text: "Billing email updated.")
            await billing.refreshAll()
        } catch {
            billingContactMessage = SettingsNotice(style: .warning, text: APIError.userFacingMessage(for: error))
        }
    }

    private func applyConfiguration() {
        var configuration = store.configuration
        configuration.authMode = authMode
        configuration.localDevUser = localUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "local-dev@kanbantasker.dev" : localUser
        configuration.apiBaseURL = URL(string: apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)) ?? URL(string: "http://localhost:5002")!
        store.applyConfiguration(configuration)
    }

    private func identityErrorMessage(_ error: any Error) -> String {
        if let apiError = error as? APIError {
            if apiError.isIdentityLinkConflict {
                return "That sign-in method is already linked to another Kanban account. Sign in with that account, or unlink it there before linking it here."
            }
            if apiError.isLastIdentityError {
                return "Add another sign-in method before removing this one."
            }
            if let message = apiError.identityReauthorizationMessage {
                return message
            }
        }
        return APIError.userFacingMessage(for: error)
    }

    private func appleLinkMessage(_ code: String) -> String {
        if code == "identity_link_conflict" {
            return "That Apple sign-in is already linked to another Kanban account."
        }
        return "Apple sign-in linking could not be completed."
    }
}

private struct SettingsNotice: Equatable {
    enum Style {
        case success
        case warning

        var color: Color {
            switch self {
            case .success: .green
            case .warning: .orange
            }
        }
    }

    var style: Style
    var text: String
}

private struct NoticeRow: View {
    var notice: SettingsNotice

    init(_ notice: SettingsNotice) {
        self.notice = notice
    }

    var body: some View {
        Label(notice.text, systemImage: notice.style == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(notice.style.color)
    }
}

private struct SettingsBillingContent: View {
    @Environment(BillingStore.self) private var billing
    @State private var region = AiRegionalAvailabilityState()
    var workspaceAccessPresentation: HostedWorkspaceAccessPresentation
    @Binding var isManagingSubscriptions: Bool
    var openBillingPortal: () -> Void
    var retryAccess: () async -> Void

    var body: some View {
        billingContent.modifier(KoraRegionObservation(region: region))
    }

    @ViewBuilder
    private var billingContent: some View {
        switch billing.overviewState {
        case .accountDeletionPending:
            Text("Account deletion is being checked. Wait for confirmed completion.")
        case .disabled:
            Text("Billing is disabled in this build.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .unresolved, .refreshing:
            BillingAccessCheckingView(message: "Checking account billing with Kanban.")
        case .unavailable(let issue):
            temporaryAccessNotice(
                title: "Billing temporarily unavailable",
                message: issue.message
            )
        case .current:
            switch workspaceAccessPresentation {
            case .checking:
                BillingAccessCheckingView(
                    message: "Checking workspace access with Kanban."
                )
            case .billingUnavailable(let message):
                temporaryAccessNotice(
                    title: "Billing temporarily unavailable",
                    message: message
                )
            case .workspaceUnavailable(let message):
                temporaryAccessNotice(
                    title: "Workspace temporarily unavailable",
                    message: message
                )
            case .workspaceLimitReached:
                WorkspaceLimitNotice()
            case .available, .subscriptionRequired:
                currentBillingContent
            }
        }
    }

    private func temporaryAccessNotice(
        title: String,
        message: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            BillingUnavailableNotice(
                title: title,
                message: message
            ) {
                await retryAccess()
            }
            if billing.managedPurchaseControlsVisible,
               billing.configuration.mode == .appleBackend,
               KTStoreKitUI.canManageSubscriptions {
                Button {
                    isManagingSubscriptions = true
                } label: {
                    Label("Manage Apple Subscriptions", systemImage: "creditcard")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var currentBillingContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if AppConfiguration.independent {
                IndependentPlanDetails(billing: billing)
            } else {
                LabeledContent("Status", value: billing.statusTitle())

                billingDivider

                Text(billing.statusDetail())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            billingDivider

            compactAICreditContent

            billingDivider

            AttachmentStorageUsageView()

            billingDivider

            NavigationLink {
                SubscriptionView()
            } label: {
                Label("Plans and billing", systemImage: "crown")
            }

            if billing.managedPurchaseControlsVisible && !billing.isComplimentaryAccess {
                if billing.isActiveSubscriptionManagedOutsideApple {
                    billingDivider
                    SettingsExternalBillingNotice()

                    if billing.isActiveSubscriptionManagedOnWeb {
                        billingDivider
                        Button {
                            openBillingPortal()
                        } label: {
                            if billing.isOpeningBillingPortal {
                                Label("Opening Billing Portal", systemImage: "hourglass")
                            } else {
                                Label("Open Billing Portal", systemImage: "safari")
                            }
                        }
                        .disabled(billing.isOpeningBillingPortal)
                    }
                } else if billing.subscriptionState.isActive && billing.isActiveSubscriptionManagedByApple {
                    if billing.configuration.mode == .appleBackend && KTStoreKitUI.canManageSubscriptions {
                        billingDivider
                        Button {
                            isManagingSubscriptions = true
                        } label: {
                            Label("Manage Apple Subscription", systemImage: "creditcard")
                        }
                    }
                } else {
                    billingDivider

                    Button {
                        Task { await billing.restorePurchases() }
                    } label: {
                        if billing.isRestoring {
                            Label("Restoring purchases", systemImage: "hourglass")
                        } else {
                            Label("Restore purchases", systemImage: "arrow.clockwise.circle")
                        }
                    }
                    .disabled(billing.isPerformingStoreKitOperation)

                    SettingsRestorePurchasesHelpText()
                }
                if let issue = billing.subscriptionPurchaseNotice {
                    billingDivider
                    Label(issue.purchaseMessage(for: billing.planResolution), systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var compactAICreditContent: some View {
        let presentation = AICreditSectionPresentation.resolve(
            access: billing.aiAccess,
            hasProducts: !billing.creditProducts.isEmpty,
            region: region.decision
        )
        RegionalCreditSummary(style: .compact, presentation: presentation, displayAccess: billing.aiAccess)
        switch presentation {
        case .checkingRegion, .regionUnavailable, .allowedWithoutProducts, .allowedWithProducts:
            EmptyView()
        case .checking:
            Label("Checking AI credit access", systemImage: "hourglass")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .unavailable:
            Label(
                "AI credit availability is temporarily unavailable",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.footnote)
            .foregroundStyle(.orange)
        case .requiresPersonal:
            Label(
                AppConfiguration.independent ? "AI is unavailable for this account." : "AI credits require the Personal plan",
                systemImage: AppConfiguration.independent ? "info.circle" : "crown"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }

    private var billingDivider: some View {
        Rectangle()
            .fill(.separator.opacity(0.55))
            .frame(height: 1)
            .frame(maxWidth: .infinity)
    }
}

private struct SettingsExternalBillingNotice: View {
    @Environment(BillingStore.self) private var billing

    private var title: String {
        billing.isActiveSubscriptionManagedOnWeb ? "Managed on web" : "Managed outside the App Store"
    }

    private var detail: String {
        if billing.isActiveSubscriptionManagedOnWeb {
            return "Use the billing portal to update, cancel, or change this subscription."
        }
        if let provider = billing.activeSubscriptionProviderDisplayName {
            return "This subscription is managed by \(provider), so Apple subscription management is hidden."
        }
        return "This subscription is not managed through the App Store."
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: billing.isActiveSubscriptionManagedOnWeb ? "globe" : "info.circle")
                .foregroundStyle(.blue)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct IdentityLinkActionRow: View {
    var title: String
    var systemImage: String
    var isDisabled: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(isDisabled ? Color.secondary : Color.blue)
                    .frame(width: 32, height: 32)
                    .background((isDisabled ? Color.secondary : Color.blue).opacity(0.12), in: Circle())
                Text(title)
                    .font(.body.weight(.medium))
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 14)
            .padding(.horizontal, 2)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.55 : 1)
    }
}

private struct SettingsRestorePurchasesHelpText: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Restore uses the Apple account signed into the App Store on this device.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct AccountDeletionSheet: View {
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var authUser: KanbanAuthUser?
    var onDeleted: (String) async -> Void
    var onSessionExpired: () async -> Void
    var recoveryOnly = false

    @State private var summary: AccountDeletionSummary?
    @State private var confirmation = ""
    @State private var message: SettingsNotice?
    @State private var isLoading = false
    @State private var isDeleting = false
    @State private var isManagingAppleSubscription = false
    @State private var deletionCoordinator: AccountDeletionCoordinator?
    @State private var deletionTask: Task<Void, Never>?
    @State private var isInitializing = true
    @State private var isRecoverySignOutPresented = false
    @State private var isSigningOutOfRecovery = false
    @State private var needsCleanupRetry = false

    private var deletionPresentation: AccountDeletionPresentation {
        AccountDeletionPresentation(
            operation: deletionCoordinator?.operation,
            isComplete: deletionCoordinator?.isComplete == true,
            isWorking: isDeleting || deletionCoordinator?.isBusy == true
                || deletionCoordinator?.isObserving == true,
            hasUncertainRequest: deletionCoordinator?.hasUncertainRequest == true,
            recoveryOnly: recoveryOnly
        )
    }

    private var confirmationText: String {
        summary?.confirmationText.nilIfBlank ?? "DELETE"
    }

    private var canDelete: Bool {
        summary?.canDelete == true
            && confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == confirmationText
            && !isLoading
            && !isDeleting
            && deletionCoordinator?.canStart == true
    }

    private var requiresAppleAuthorization: Bool {
        (authUser ?? store.authService.currentUser)?.hasLinkedAppleIdentity == true
    }

    private var blocksDismissal: Bool {
        recoveryOnly || isDeleting || deletionCoordinator?.isObserving == true
            || deletionCoordinator?.hasUncertainRequest == true
            || (deletionCoordinator?.operation != nil && deletionCoordinator?.isComplete != true)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let coordinator = deletionCoordinator, recoveryOnly || coordinator.operation != nil || coordinator.hasUncertainRequest || coordinator.message != nil {
                    deletionProgress(coordinator)
                }
                if let message {
                    Section {
                        NoticeRow(message)
                    }
                }

                if isInitializing && deletionCoordinator?.operation == nil
                    && deletionCoordinator?.hasUncertainRequest != true && !recoveryOnly {
                    Section {
                        ProgressView("Checking deletion status…")
                    }
                } else if !deletionPresentation.showsConfirmation {
                    // Accepted/uncertain requests have one recovery surface, not
                    // a second disabled confirmation form beneath the progress.
                } else if isLoading {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading deletion summary...")
                        }
                    }
                } else if let summary {
                    summarySections(summary)
                } else {
                    Section {
                        Text("Account deletion details could not be loaded.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle(deletionPresentation.showsConfirmation ? "Delete Kanban account?" : "Account deletion")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if !blocksDismissal {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            dismiss()
                        }
                    }
                }
            }
            .task {
                await initializeDeletion()
            }
            .onDisappear { deletionTask?.cancel() }
            .interactiveDismissDisabled(blocksDismissal)
            .confirmationDialog("Sign out while deletion is unresolved?", isPresented: $isRecoverySignOutPresented, titleVisibility: .visible) {
                Button("Sign out") {
                    guard deletionPresentation.allowsRecoverySignOut, !isSigningOutOfRecovery else { return }
                    isSigningOutOfRecovery = true
                    deletionTask?.cancel()
                    // Do not attach this to the disappearing sheet's task: session
                    // generation changes dismiss it before normal sign-out finishes.
                    Task { await store.signOut() }
                }
                Button("Stay here", role: .cancel) { }
            } message: {
                Text("Signing out does not cancel deletion. Its recovery information stays on this device so you can check the status from sign-in.")
            }
            .onChange(of: store.accountSessionGeneration) { _, _ in
                deletionTask?.cancel()
                deletionCoordinator = nil
                dismiss()
            }
            .ktManageSubscriptionsSheet(isPresented: $isManagingAppleSubscription)
        }
        .ktAdaptiveSheetSizing(minimumWidth: 520, idealWidth: 640, maximumWidth: 780,
                               minimumHeight: 500, idealHeight: 680, maximumHeight: 820)
    }

    @ViewBuilder
    private func summarySections(_ summary: AccountDeletionSummary) -> some View {
        Section {
            Text("This permanently deletes cloud data where this account is the only member. Shared workspaces stay available to remaining members.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }

        Section("Cloud data") {
            LabeledContent("Workspaces", value: "\(summary.workspaceCount)")
            LabeledContent("Only-member workspaces", value: "\(summary.soleMemberWorkspaceCount)")
            LabeledContent("Shared workspaces", value: "\(summary.sharedWorkspaceCount)")
            LabeledContent("Boards", value: "\(summary.boardCount)")
            LabeledContent("Tasks", value: "\(summary.taskCount)")
            LabeledContent("Lists", value: "\(summary.listCount)")
        }

        if summary.connectedMicrosoftTodoCount > 0 {
            Section("Integrations") {
                Label("Microsoft To Do connection will be removed.", systemImage: "checklist")
            }
        }

        if AppConfiguration.independent || !billing.commerceVisible {
            if summary.billingRequiresExternalSubscriptionManagement || summary.isAppleManagedActiveSubscription
                || summary.isGooglePlayManagedActiveSubscription {
                Section("Billing") {
                    Text("Deleting this account may not cancel an external subscription. Contact your server operator to manage billing.")
                }
            }
        } else {
            Section("Billing") {
                LabeledContent("Status", value: summary.billingSubscriptionStatus?.nilIfBlank ?? "No active subscription")
                if summary.billingRequiresExternalSubscriptionManagement {
                    Label(
                        summary.externalSubscriptionManagementMessage?.nilIfBlank
                            ?? "Subscriptions started outside Kanban must be managed with their original provider.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                }
                if summary.isAppleManagedActiveSubscription {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(
                            "Deleting your Kanban account does not cancel your App Store subscription. Cancel it through Apple to stop future billing.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)

                        Text("You can delete now, but you may continue to be billed until the subscription is canceled.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if KTStoreKitUI.canManageSubscriptions {
                            Button {
                                isManagingAppleSubscription = true
                            } label: {
                                Label("Manage Apple Subscription", systemImage: "creditcard")
                            }
                        }
                    }
                }
                if summary.isGooglePlayManagedActiveSubscription {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(
                            "Deleting your Kanban account does not cancel your Google Play subscription. Cancel it in Google Play to stop future billing.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)

                        Text("You can delete now, but you may continue to be billed until the subscription is canceled.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Link(destination: URL(string: "https://play.google.com/store/account/subscriptions")!) {
                            Label("Manage in Google Play", systemImage: "arrow.up.forward")
                        }
                    }
                }
            }
        }

        if requiresAppleAuthorization {
            Section {
                Text("Apple may ask you to confirm once more so Kanban can revoke its Sign in with Apple token.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if !summary.deletedData.isEmpty {
            Section("Deleted data") {
                ForEach(summary.deletedData, id: \.self) { item in
                    Label(item, systemImage: "trash")
                }
            }
        }

        if !summary.retainedData.isEmpty {
            Section("Retained records") {
                ForEach(summary.retainedData, id: \.self) { item in
                    Label(item, systemImage: "archivebox")
                }
            }
        }

        Section {
            AccountDeletionConfirmationField(confirmationText: confirmationText, confirmation: $confirmation)
        }

        Section {
            Button(role: .destructive) {
                deletionTask = Task { await deleteAccount() }
            } label: {
                if isDeleting {
                    Label("Deleting account", systemImage: "hourglass")
                } else {
                    Label("Delete account", systemImage: "trash")
                }
            }
            .disabled(!canDelete)
        }
    }

    private func loadSummaryIfNeeded() async {
        guard summary == nil, !isLoading else { return }
        isLoading = true
        message = nil
        defer { isLoading = false }
        do {
            summary = try await store.api.getAccountDeletionSummary()
        } catch {
            if case AuthError.sessionUnavailable = error {
                dismiss()
                await onSessionExpired()
                return
            }
            message = SettingsNotice(style: .warning, text: APIError.userFacingMessage(for: error))
        }
    }

    private func deleteAccount() async {
        guard let coordinator = deletionCoordinator, coordinator.canStart, summary != nil else { return }
        guard confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == confirmationText else {
            message = SettingsNotice(style: .warning, text: "Type \(confirmationText) to confirm deletion.")
            return
        }
        let generation = store.accountSessionGeneration
        isDeleting = true
        message = nil
        defer { isDeleting = false }
        var appleCode: String?
        if requiresAppleAuthorization {
            do { appleCode = try await store.authService.requestAppleAuthorizationCodeForAccountDeletion() }
            catch {
                message = SettingsNotice(style: .warning, text: "Fresh Apple confirmation is required. Your deletion request was not started.")
                return
            }
        }
        guard generation == store.accountSessionGeneration, !Task.isCancelled else { return }
        await coordinator.start(AccountDeletionRequest(
            confirmation: confirmationText, appleAuthorizationCode: appleCode,
            appleAuthorizationCodeClient: appleCode == nil ? nil : "ios", saveLocalFirst: false))
        await coordinator.poll()
        await finishIfConfirmed(coordinator, generation: generation)
    }

    private func initializeDeletion() async {
        defer { isInitializing = false }
        guard let accountID = store.authService.currentUser?.id else { return }
        let generation = store.accountSessionGeneration
        let baseURL = store.configuration.apiBaseURL
        let initiatingAuth = store.authService
        let ownsContext: @MainActor @Sendable () -> Bool = {
            store.accountSessionGeneration == generation
                && store.authService.currentUser?.id == accountID
                && store.configuration.apiBaseURL == baseURL
        }
        let coordinator = AccountDeletionCoordinator(
            api: AccountDeletionAPI(baseURL: baseURL, headers: [:],
                authenticatedHeaders: { try await initiatingAuth.authenticationHeaders() },
                ownsContext: ownsContext),
            persistence: AccountDeletionReceiptStore(baseURL: baseURL, accountID: accountID),
            ownsContext: ownsContext)
        deletionCoordinator = coordinator
        // Saved receipts and completion markers can recover without first
        // refreshing a session that the completed workflow may have revoked.
        await coordinator.restore()
        guard ownsContext(), !Task.isCancelled else { return }
        if coordinator.canStart && !recoveryOnly {
            await loadSummaryIfNeeded()
        }
        await coordinator.poll()
        await finishIfConfirmed(coordinator, generation: generation)
    }

    @ViewBuilder
    private func deletionProgress(_ coordinator: AccountDeletionCoordinator) -> some View {
        Section("Deletion status") {
            AccountDeletionStatusContent(presentation: deletionPresentation, notice: coordinator.message)

            if needsCleanupRetry {
                Button("Retry local cleanup") {
                    let generation = store.accountSessionGeneration
                    deletionTask = Task { await finishIfConfirmed(coordinator, generation: generation) }
                }
            }
            if deletionPresentation.showsRecoveryActions {
                Button("Check status") {
                    deletionTask?.cancel()
                    deletionTask = Task {
                        let generation = store.accountSessionGeneration
                        await coordinator.refresh()
                        await coordinator.poll()
                        await finishIfConfirmed(coordinator, generation: generation)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                if coordinator.operation?.needsAppleAuthorization == true {
                    Button("Confirm with Apple") {
                        deletionTask = Task { await resumeDeletion(coordinator) }
                    }
                }
            }
            if coordinator.operation?.state == "reconciliation_required" {
                AccountDeletionSupportLink()
            }
        }
        if deletionPresentation.allowsRecoverySignOut {
            Section {
                Button("Sign out") { isRecoverySignOutPresented = true }
                    .disabled(isSigningOutOfRecovery)
            } footer: {
                Text("Signing out does not cancel deletion. You can check its status from the sign-in screen.")
            }
        }
    }

    private func resumeDeletion(_ coordinator: AccountDeletionCoordinator) async {
        let generation = store.accountSessionGeneration
        isDeleting = true
        defer { isDeleting = false }
        do {
            let freshCode = try await store.authService.requestAppleAuthorizationCodeForAccountDeletion()
            guard generation == store.accountSessionGeneration, !Task.isCancelled else { return }
            await coordinator.resume(appleCode: freshCode)
            await coordinator.poll()
            await finishIfConfirmed(coordinator, generation: generation)
        } catch {
            message = SettingsNotice(style: .warning, text: "Fresh Apple confirmation is still required. The accepted deletion was not restarted.")
        }
    }

    private func finishIfConfirmed(_ coordinator: AccountDeletionCoordinator, generation: UInt) async {
        guard generation == store.accountSessionGeneration, !Task.isCancelled, coordinator.isComplete else { return }
        needsCleanupRetry = false
        await onDeleted(coordinator.legacyCompletion?.completionNotice ?? coordinator.operation?.completionNotice ?? "Account deleted.")
        if generation == store.accountSessionGeneration, store.isSignedIn {
            needsCleanupRetry = true
        }
    }
}

struct AccountDeletionConfirmationField: View {
    let confirmationText: String
    @Binding var confirmation: String

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 10) {
            Text("Type \(confirmationText) to confirm.")
                .font(.subheadline)
            TextField("Confirmation", text: $confirmation, prompt: Text(confirmationText))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel("Type \(confirmationText) to confirm account deletion")
                .autocorrectionDisabled()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        #else
        Text("Type \(confirmationText) to confirm.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        TextField(confirmationText, text: $confirmation)
            .ktNoAutocapitalization()
            .autocorrectionDisabled()
        #endif
    }
}

struct AccountDeletionSupportLink: View {
    var body: some View {
        if let url = ManagedServiceLinks.current?.deletion {
            Link(destination: url) {
                Label("Contact support", systemImage: "envelope")
            }
        } else if let url = OperatorServiceLinks.current.support {
            Link("Contact support", destination: url)
        } else {
            Text("Contact your server operator for help with account deletion.")
        }
    }
}

/// One coherent status row, rather than a spinner, explanation and disabled
/// action separated into unrelated Form rows. Recovery actions stay sheet-owned.
struct AccountDeletionStatusContent: View {
    let presentation: AccountDeletionPresentation
    var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let label = presentation.progressLabel {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text(label)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text(presentation.statusText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let notice {
                Text(notice)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct BillingEmailPicker: View {
    var options: [String]
    @Binding var selectedEmail: String
    var isBusy: Bool
    var onCancel: () -> Void
    var onSave: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(options, id: \.self) { email in
                        BillingEmailOptionRow(email: email, isSelected: email == selectedEmail) {
                            selectedEmail = email
                        }
                    }
                } header: {
                    Text("Billing email")
                } footer: {
                    Text("Choose a verified email from a linked sign-in method. This is used for receipts and billing notices only.")
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("Billing Email")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isBusy ? "Saving" : "Save", action: onSave)
                        .disabled(isBusy || selectedEmail.isEmpty)
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 220, idealHeight: 300, maximumHeight: 400)
    }

}

/// Show the complete address before saving; native menu pickers can truncate
/// both the selected value and alternatives at large accessibility sizes.
struct BillingEmailOptionRow: View {
    let email: String
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: email)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: email))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
