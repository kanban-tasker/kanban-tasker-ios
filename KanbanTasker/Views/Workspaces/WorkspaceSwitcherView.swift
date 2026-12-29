import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

struct WorkspaceSwitcherButton: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.ktPlatformContext) private var platform
    @State private var isPresented = false
    var showsCounts = false

    private var usesExpandedSidebarWidth: Bool {
#if os(macOS)
        true
#else
        platform.usesSidebarNavigation
#endif
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "building.2.crop.circle")
                    .font(.caption.weight(.bold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.selectedWorkspaceName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsCounts, let workspace = store.selectedWorkspace {
                        Text(CountLabelText.workspaceContents(boards: workspace.boardCount, lists: workspace.listCount))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if platform.usesSidebarNavigation {
                    Spacer(minLength: 8)
                }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, showsCounts ? 8 : 7)
            .frame(maxWidth: usesExpandedSidebarWidth ? .infinity : 180, alignment: .leading)
            .modifier(WorkspaceSwitcherChrome(usesRegularSidebar: usesExpandedSidebarWidth))
        }
        .buttonStyle(.plain)
        .frame(
            maxWidth: usesExpandedSidebarWidth ? .infinity : nil,
            alignment: .leading
        )
        .contentShape(Rectangle())
        .accessibilityLabel("Current workspace, \(store.selectedWorkspaceName)")
        .sheet(isPresented: $isPresented) {
            WorkspaceSwitcherSheet()
                .ktAdaptiveSheetSizing(
                    minimumWidth: 560,
                    idealWidth: 680,
                    maximumWidth: 820,
                    minimumHeight: platform.isDesktop ? 440 : 560,
                    idealHeight: platform.isDesktop ? 600 : 720,
                    maximumHeight: platform.isDesktop ? 760 : 940
                )
        }
    }
}

private struct WorkspaceSwitcherChrome: ViewModifier {
    var usesRegularSidebar: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if usesRegularSidebar {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.separator.opacity(0.24), lineWidth: 1)
                }
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(.separator.opacity(0.24), lineWidth: 1)
                }
        }
    }
}

struct WorkspaceContextBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        if horizontalSizeClass == .compact {
            WorkspacePickerRow()
                .padding(.horizontal, KTDesign.screenPadding)
        }
    }
}

struct WorkspacePickerRow: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isPresented = false
    var nameLineLimit = 1

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: "building.2")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.selectedWorkspaceName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : nameLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                    if let workspace = store.selectedWorkspace {
                        Text(CountLabelText.workspaceContents(boards: workspace.boardCount, lists: workspace.listCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Select workspace")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.separator.opacity(0.22), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose workspace. Current workspace, \(store.selectedWorkspaceName)")
        .sheet(isPresented: $isPresented) {
            WorkspaceSwitcherSheet()
        }
    }
}

struct WorkspacesView: View {
    var usesExistingNavigation = false
    var body: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            WorkspaceManagementAccessContent()
                .navigationTitle("Workspaces")
                .ktInlineNavigationTitle()
        }
    }
}

private struct WorkspaceSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WorkspaceManagementAccessContent(isCompactSheet: true)
                .navigationTitle("Workspaces")
                .ktInlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

private struct WorkspaceManagementAccessContent: View {
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    @Environment(WorkspaceAccessRefreshCoordinator.self) private var workspaceAccessRefreshCoordinator
    var isCompactSheet = false

    private var accessPresentation: HostedWorkspaceAccessPresentation {
        store.hostedWorkspaceAccessResolution(
            billingIsEnabled: billing.isEnabled,
            billingAccess: billing.workspaceAccess,
            billingIssue: billing.billingAvailabilityIssue,
            accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
            billingRevision: billing.workspaceAccessRefreshRevision
        ).presentation
    }

    @ViewBuilder
    var body: some View {
        Group {
            switch accessPresentation {
            case .available:
                WorkspaceManagementContent(isCompactSheet: isCompactSheet)
            case .checking:
                BillingAccessCheckingView(message: "Checking workspace access with Kanban.")
                    .padding(KTDesign.screenPadding)
            case .billingUnavailable(let message):
                VStack(spacing: 12) {
                    BillingUnavailableNotice(message: message) {
                        await retryWorkspaceAccess()
                    }
                    downloadLink
                }
                .padding(KTDesign.screenPadding)
            case .workspaceUnavailable(let message):
                BillingUnavailableNotice(
                    title: "Workspace temporarily unavailable",
                    message: message
                ) {
                    await retryWorkspaceAccess()
                }
                .padding(KTDesign.screenPadding)
            case .workspaceLimitReached:
                VStack(spacing: 12) {
                    WorkspaceLimitNotice()
                    downloadLink
                }
                .padding(KTDesign.screenPadding)
            case .subscriptionRequired:
                VStack(spacing: 12) {
                    PersonalRequiredView(featureKey: "workspace_access")
                    downloadLink
                }
                .padding(KTDesign.screenPadding)
            }
        }
        .subscriptionPresentationHost(source: .workspaceLimit)
    }

    @ViewBuilder
    private var downloadLink: some View {
        if let url = workspaceDownloadURL {
            Link("Download workspaces on the web", destination: url)
                .frame(minHeight: 44)
        }
    }

    private var workspaceDownloadURL: URL? {
        switch store.configuration.apiBaseURL.host {
        case "api.kanbantasker.app": URL(string: "https://cloud.kanbantasker.app/workspaces")
        case "api-staging.kanbantasker.app": URL(string: "https://staging.kanbantasker.app/workspaces")
        default: nil
        }
    }

    private func retryWorkspaceAccess() async {
        workspaceAccessRefreshCoordinator.align(
            toAccountSessionGeneration: store.accountSessionGeneration
        )
        _ = await workspaceAccessRefreshCoordinator.refresh(trigger: .explicit) {
            let didRevalidate = await store.retryHostedWorkspaceAccess(
                billingIsEnabled: billing.isEnabled,
                force: true
            ) {
                await billing.refreshAccountBilling(forceRefresh: true)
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
                || accessPresentation.showsSubscriptionActions
        }
    }
}

private struct WorkspaceEditorRoute: Identifiable {
    let id = UUID()
    let workspace: Workspace
    let account: UInt
}

private struct WorkspaceManagementContent: View {
    @Environment(BillingStore.self) private var billing
    @Environment(WorkspaceStore.self) private var store
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    @State private var query = ""
    @State private var selectedTab: WorkspaceCatalogTab = .active
    @State private var editingWorkspace: WorkspaceEditorRoute?
    @State private var archiveTarget: Workspace?
    @State private var deleteTarget: Workspace?
    @State private var exportTarget: Workspace?
    @State private var busyWorkspaceId: Int?
    @State private var operationError: String?
    @State private var exportCoordinator = WorkspaceExportCoordinator()
    @State private var scrollWorkspaceID: Int?
    @State private var visibleWorkspaceIDs: Set<Int> = []
    @FocusState private var isWorkspaceSearchFocused: Bool
    var isCompactSheet = false

    private var sourceWorkspaces: [Workspace] {
        if store.usesBoundedDiscoveryCatalogs { return store.workspaceDiscovery.items.map(\.details) }
        let catalog = store.workspaceCatalog.isEmpty ? store.workspaces : store.workspaceCatalog
        if isCompactSheet || selectedTab == .active {
            return catalog.filter { $0.archivedAt == nil }
        }
        return catalog.filter { $0.archivedAt != nil }
    }

    private var filteredWorkspaces: [Workspace] {
        if store.usesBoundedDiscoveryCatalogs { return sourceWorkspaces }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return sourceWorkspaces }
        return sourceWorkspaces.filter {
            $0.name.localizedCaseInsensitiveContains(text)
                || $0.description.localizedCaseInsensitiveContains(text)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isCompactSheet {
                    if platform.isDesktop {
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Active workspaces")
                                    .font(.headline)
                                Text("\(count(for: .active)) available")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 16)
                            addButton
                        }
                        .padding(.horizontal, KTDesign.screenPadding)
                        .padding(.top, 6)
                    } else {
                        Text(billing.commerceVisible
                            ? "Switch between workspaces without changing your subscription or AI credit balance."
                            : "Choose a workspace to open its boards and tasks.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, KTDesign.screenPadding)
                            .padding(.top, 4)
                    }
                } else {
                    ScreenHeader(title: "Workspaces", subtitle: "Boards and lists stay organized by workspace.") {
                        addButton
                    }
                }

                if isCompactSheet && !platform.isDesktop {
                    HStack {
                        Spacer()
                        addButton
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                }

                searchField
                    .padding(.horizontal, KTDesign.screenPadding)

                if !isCompactSheet {
                    Picker("Workspace status", selection: $selectedTab) {
                        ForEach(WorkspaceCatalogTab.allCases) { tab in
                            Text("\(tab.title) \(count(for: tab))").tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, KTDesign.screenPadding)
                }

                if let operationError {
                    Label(operationError, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .padding(.horizontal, KTDesign.screenPadding)
                }

                if store.usesBoundedDiscoveryCatalogs {
                    catalogStatus
                }

                LazyVStack(spacing: 10) {
                    if store.usesBoundedDiscoveryCatalogs, store.workspaceDiscovery.window?.hasEarlier == true {
                        Button("Previous workspaces") { Task { await store.workspaceDiscovery.previous() } }
                            .frame(minHeight: 44).disabled(store.workspaceDiscovery.isLoading)
                    }
                    ForEach(filteredWorkspaces) { workspace in
                        WorkspaceRow(
                            workspace: workspace,
                            isSelected: workspace.id == store.selectedWorkspace?.id,
                            isBusy: busyWorkspaceId == workspace.id,
                            select: workspace.archivedAt == nil ? {
                                let account = store.accountSessionGeneration
                                Task {
                                    guard store.accountSessionGeneration == account else { return }
                                    if store.usesBoundedDiscoveryCatalogs {
                                        if await store.selectDiscoveredWorkspace(id: workspace.id, account: account) { dismiss() }
                                    } else { await store.selectWorkspace(workspace); dismiss() }
                                }
                            } : nil,
                            edit: isOwner(workspace) && workspace.archivedAt == nil ? { editingWorkspace = WorkspaceEditorRoute(workspace: workspace, account: store.accountSessionGeneration) } : nil,
                            archive: isOwner(workspace) && workspace.archivedAt == nil ? { archiveTarget = workspace } : nil,
                            restore: isOwner(workspace) && workspace.archivedAt != nil ? { restore(workspace) } : nil,
                            export: isOwner(workspace) ? { exportTarget = workspace } : nil,
                            delete: isOwner(workspace) && workspace.archivedAt != nil ? { deleteTarget = workspace } : nil,
                            recheck: store.usesBoundedDiscoveryCatalogs && store.discoveryWriteNeedsRefresh(kind: .workspace, id: workspace.id, account: store.accountSessionGeneration)
                                ? { recheck(workspace) } : nil
                        )
                        .id(workspace.id)
                    }
                    if store.usesBoundedDiscoveryCatalogs, store.workspaceDiscovery.window?.hasMore == true {
                        Button("More workspaces") { Task { await store.workspaceDiscovery.next() } }
                            .frame(minHeight: 44).disabled(store.workspaceDiscovery.isLoading)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, KTDesign.screenPadding)

                if isCompactSheet {
                    NavigationLink {
                        WorkspaceManagementContent()
                            .navigationTitle("Workspaces")
                            .ktInlineNavigationTitle()
                    } label: {
                        Label("Manage archived workspaces", systemImage: "archivebox")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal, KTDesign.screenPadding)
                }

                if filteredWorkspaces.isEmpty {
                    EmptyStateView(
                        icon: "building.2.crop.circle",
                        title: selectedTab == .archived ? "No archived workspaces" : "No workspaces found",
                        message: selectedTab == .archived
                            ? "Archived workspaces will appear here until they are restored or permanently deleted."
                            : "Try another search or create a workspace."
                    )
                    .frame(minHeight: 260)
                    .padding(.horizontal, KTDesign.screenPadding)
                }
            }
            .padding(.bottom, KTDesign.scrollBottomPadding)
        }
        .scrollPosition(id: $scrollWorkspaceID)
        .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
            guard store.usesBoundedDiscoveryCatalogs, let window = store.workspaceDiscovery.window else { return }
            visibleWorkspaceIDs = Set(ids)
            updateWorkspacePins()
            let first = window.items.first(where: { ids.contains($0.id) })?.id
            let last = window.items.last(where: { ids.contains($0.id) })?.id
            window.visibleTaskID = first
            let search = query
            Task {
                guard store.workspaceDiscovery.window === window, query == search,
                      visibleWorkspaceIDs == Set(ids) else { return }
                await store.workspaceDiscovery.continueVisible(first: first, last: last)
            }
        }
        .onChange(of: editingWorkspace?.id) { _, _ in updateWorkspacePins() }
        .onChange(of: store.accountSessionGeneration) { _, _ in retireCatalogPresentation() }
        .onChange(of: store.workspaceDiscovery.hasLostAuthority) { _, denied in if denied { retireCatalogPresentation() } }
        .onChange(of: store.workspaceDiscovery.window?.restorationGeneration) { _, _ in
            if let window = store.workspaceDiscovery.window, let restored = window.restorationID,
               scrollWorkspaceID.map({ id in !window.items.contains { $0.id == id } }) ?? true {
                scrollWorkspaceID = restored
            }
        }
        .background(Color.ktGroupedBackground.ignoresSafeArea())
        .task(id: store.usesBoundedDiscoveryCatalogs ? "\(store.accountSessionGeneration):\(query):\(selectedTab.rawValue):\(store.discoveryMutationRevision)" : "legacy") {
            await refreshCatalog()
        }
        .refreshable {
            await refreshCatalog()
        }
        .sheet(item: $editingWorkspace) { route in
            NavigationStack {
                WorkspaceEditorView(workspace: route.workspace, account: route.account).id(route.id)
            }
            .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                                   minimumHeight: 320, idealHeight: 420, maximumHeight: 600)
        }
        .alert(
            "Archive workspace?",
            isPresented: Binding(get: { archiveTarget != nil }, set: { if !$0 { archiveTarget = nil } }),
            presenting: archiveTarget
        ) { workspace in
            Button("Archive \(workspace.name)", role: .destructive) {
                archive(workspace)
            }
            Button("Cancel", role: .cancel) { archiveTarget = nil }
        } message: { workspace in
            Text("Its data is retained and can be restored. It leaves active workspace selectors, reminders are suspended, and attachments continue to count toward storage.")
        }
        .sheet(item: $exportTarget) { workspace in
            WorkspaceExportProgressView(workspace: workspace, coordinator: exportCoordinator)
                .onAppear { exportCoordinator.start(workspace: workspace, api: store.api) }
        }
        .sheet(item: $deleteTarget) { workspace in
            WorkspacePermanentDeletionView(workspace: workspace)
        }
    }

    private func count(for tab: WorkspaceCatalogTab) -> String {
        if store.usesBoundedDiscoveryCatalogs {
            guard let counts = store.workspaceDiscovery.counts else { return "—" }
            return String(tab == .active ? counts.activeCount : counts.archivedCount)
        }
        let catalog = store.workspaceCatalog.isEmpty ? store.workspaces : store.workspaceCatalog
        switch tab {
        case .active:
            return String(catalog.count { $0.archivedAt == nil })
        case .archived:
            return String(catalog.count { $0.archivedAt != nil })
        }
    }

    private func isOwner(_ workspace: Workspace) -> Bool {
        workspace.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "owner"
    }

    private func refreshCatalog() async {
        if store.usesBoundedDiscoveryCatalogs {
            await store.loadWorkspaceDiscovery(query: query, archive: isCompactSheet || selectedTab == .active ? .active : .archived)
            return
        }
        do {
            try await store.refreshWorkspaceCatalog()
            operationError = nil
        } catch {
            operationError = APIError.userFacingMessage(for: error)
        }
    }

    private func updateWorkspacePins() {
        store.workspaceDiscovery.window?.pinnedTaskIDs = visibleWorkspaceIDs.union(Set([editingWorkspace?.workspace.id].compactMap { $0 }.filter { $0 > 0 }))
    }

    private func retireCatalogPresentation() {
        editingWorkspace = nil; archiveTarget = nil; deleteTarget = nil; exportTarget = nil
        busyWorkspaceId = nil; scrollWorkspaceID = nil; visibleWorkspaceIDs = []
    }

    @ViewBuilder private var catalogStatus: some View {
        if store.workspaceDiscovery.isLoading || store.workspaceDiscovery.window?.isLoading == true { ProgressView("Loading workspaces") }
        if let message = store.workspaceDiscovery.errorMessage {
            VStack(alignment: .leading) {
                AgendaWarningView(message: message)
                Button("Refresh workspaces") { Task { await refreshCatalog() } }.frame(minHeight: 44)
            }.padding(.horizontal, KTDesign.screenPadding)
        }
    }

    private func archive(_ workspace: Workspace) {
        guard busyWorkspaceId == nil else { return }
        let account = store.accountSessionGeneration
        busyWorkspaceId = workspace.id
        Task {
            guard store.accountSessionGeneration == account else { busyWorkspaceId = nil; return }
            defer { if store.accountSessionGeneration == account { busyWorkspaceId = nil; archiveTarget = nil } }
            do {
                try await store.archiveWorkspace(workspace)
                guard store.accountSessionGeneration == account else { return }
                operationError = nil
            } catch {
                if store.accountSessionGeneration == account {
                    operationError = store.discoveryWriteNeedsRefresh(kind: .workspace, id: workspace.id, account: account)
                        ? store.errorMessage : APIError.userFacingMessage(for: error)
                }
            }
        }
    }

    private func recheck(_ workspace: Workspace) {
        guard busyWorkspaceId == nil else { return }
        let account = store.accountSessionGeneration
        busyWorkspaceId = workspace.id
        Task {
            guard store.accountSessionGeneration == account else { return }
            defer { if store.accountSessionGeneration == account { busyWorkspaceId = nil } }
            let confirmed = await store.recheckDiscoveryWrite(kind: .workspace, id: workspace.id, account: account, workspace: 0)
            guard store.accountSessionGeneration == account else { return }
            operationError = confirmed ? nil : store.errorMessage
            if confirmed { await refreshCatalog() }
        }
    }

    private func restore(_ workspace: Workspace) {
        guard busyWorkspaceId == nil else { return }
        let account = store.accountSessionGeneration
        busyWorkspaceId = workspace.id
        Task {
            guard store.accountSessionGeneration == account else { busyWorkspaceId = nil; return }
            defer { if store.accountSessionGeneration == account { busyWorkspaceId = nil } }
            do {
                try await store.restoreWorkspace(workspace)
                guard store.accountSessionGeneration == account else { return }
                operationError = nil
            } catch {
                guard store.accountSessionGeneration == account else { return }
                switch WorkspaceRestoreFailureResolution.resolve(error) {
                case .billingUnavailable(let issue):
                    operationError = issue.message
                case .workspaceLimit(let message):
                    operationError = message
                    subscriptionPresentation.present(.workspaceLimit, commerceVisible: billing.commerceVisible)
                case .other(let message):
                    operationError = store.discoveryWriteNeedsRefresh(kind: .workspace, id: workspace.id, account: account)
                        ? store.errorMessage : message
                }
            }
        }
    }

    private var addButton: some View {
        Button {
            editingWorkspace = WorkspaceEditorRoute(workspace: .blank, account: store.accountSessionGeneration)
        } label: {
            Label("Workspace", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
    }

    @ViewBuilder
    private var searchField: some View {
        #if os(macOS)
        searchFieldContent
            .focusEffectDisabled()
            .ktDesktopInputSurface(
                isFocused: isWorkspaceSearchFocused,
                horizontalPadding: 12,
                verticalPadding: 12
            )
        #else
        searchFieldContent
            .padding(12)
            .background(
                Color.ktSecondaryGroupedBackground,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        #endif
    }

    private var searchFieldContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search workspaces", text: $query)
                .ktNoAutocapitalization()
                .focused($isWorkspaceSearchFocused)
                .submitLabel(.search)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear workspace search")
            }
        }
    }
}

private enum WorkspaceCatalogTab: String, CaseIterable, Identifiable {
    case active
    case archived

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

struct WorkspaceRow: View {
    var workspace: Workspace
    var isSelected: Bool
    var isBusy: Bool
    var select: (() -> Void)?
    var edit: (() -> Void)?
    var archive: (() -> Void)?
    var restore: (() -> Void)?
    var export: (() -> Void)?
    var delete: (() -> Void)?
    var recheck: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            workspaceSummary
            if let export, !isBusy {
                Button(action: export) {
                    Label("Download ZIP", systemImage: "arrow.down.to.line")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityHint("Saves a copy of \(workspace.name).")
            }
        }
        .padding(14)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(isSelected ? Color.green.opacity(0.5) : Color.secondary.opacity(0.18), lineWidth: 1)
        }
    }

    private var workspaceSummary: some View {
        HStack(spacing: 8) {
            Button(action: { select?() }) {
                rowContent
            }
            .buttonStyle(.plain)
            .disabled(select == nil || isBusy)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityLabel("\(workspace.name), \(CountLabelText.boards(workspace.boardCount)), \(CountLabelText.lists(workspace.listCount))")
            .accessibilityHint(accessibilityHint)

            if isBusy {
                ProgressView()
                    .frame(width: 44, height: 44)
            } else if edit != nil || archive != nil || restore != nil || delete != nil || recheck != nil {
                workspaceActionsMenu
            }
        }
    }

    private var accessibilityHint: String {
        if isSelected { return "Current workspace" }
        if select == nil { return "Archived workspace" }
        return "Switches to this workspace"
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(isSelected ? 0.18 : 0.1))
                Image(systemName: "building.2")
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 6) {
                Text(workspace.name)
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !workspace.description.isEmpty {
                    Text(workspace.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    if isSelected {
                        Text("Current")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.green.opacity(0.14), in: Capsule())
                            .fixedSize()
                    }

                    Text("\(CountLabelText.workspaceContents(boards: workspace.boardCount, lists: workspace.listCount)) · \(workspace.role)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let archivedAt = workspace.archivedAt {
                    Text("Archived \(archivedAt.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var workspaceActionsMenu: some View {
        Menu {
            if let recheck { Button("Recheck existing workspace", systemImage: "arrow.clockwise", action: recheck) }
            if let edit { Button("Edit details", systemImage: "pencil", action: edit) }
            if let archive { Button("Archive", systemImage: "archivebox", role: .destructive, action: archive) }
            if let restore { Button("Restore", systemImage: "arrow.uturn.backward", action: restore) }
            if let delete { Button("Delete permanently", systemImage: "trash", role: .destructive, action: delete) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.headline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Workspace actions for \(workspace.name)")
    }
}

private struct WorkspaceExportProgressView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var workspace: Workspace
    var coordinator: WorkspaceExportCoordinator
    @State private var saving = false
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Spacer()
                Image(systemName: coordinator.progress == .ready ? "checkmark.circle.fill" : "archivebox")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(coordinator.progress == .ready ? .green : Color.accentColor)

                VStack(spacing: 8) {
                    Text(coordinator.progress == .ready ? "Export ready" : "Exporting workspace")
                        .font(.title3.weight(.bold))
                    Text(coordinator.progress.message ?? "Save the ZIP, then extract it and open Start here.html to find your spreadsheets and attachments.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if coordinator.progress.isWorking || saving {
                    ProgressView()
                }

                #if os(macOS)
                if let package = coordinator.package, !saving {
                    if saveFailed {
                        Text("The ZIP couldn’t be saved. Try another name or location.")
                            .foregroundStyle(.red)
                    }
                    WorkspaceZipSaveButton { window in
                        presentSavePanel(for: package, in: window)
                    }
                    .fixedSize()
                }
                #endif

                if case .failed = coordinator.progress {
                    Button("Try Again") {
                        coordinator.reset()
                        coordinator.start(workspace: workspace, api: store.api)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .padding(24)
            .navigationTitle(workspace.name)
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if coordinator.progress.isWorking {
                        Button("Cancel", role: .cancel) {
                            Task {
                                await coordinator.cancel()
                                dismiss()
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !coordinator.progress.isWorking && !saving {
                        Button("Done") {
                            coordinator.reset()
                            dismiss()
                        }
                    }
                }
            }
            #if canImport(UIKit)
            .sheet(item: packageBinding, onDismiss: {
                coordinator.cleanupPackage()
                dismiss()
            }) { package in
                WorkspaceExportSaveSheet(package: package)
            }
            #endif
            .interactiveDismissDisabled(coordinator.progress.isWorking || saving)
            .onDisappear {
                coordinator.reset()
            }
        }
    }

    #if os(macOS)
    private func presentSavePanel(for package: WorkspaceExportPackage, in window: NSWindow) {
        guard !saving, window.attachedSheet == nil else { return }
        saveFailed = false
        let panel = NSSavePanel()
        panel.nameFieldStringValue = package.fileName
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let destination = panel.url, coordinator.package?.id == package.id else { return }
            saving = true
            Task {
                defer { saving = false }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try WorkspaceExportFileSaver.save(from: package.fileURL, to: destination)
                    }.value
                    guard coordinator.package?.id == package.id else { return }
                    coordinator.cleanupPackage()
                    dismiss()
                } catch {
                    saveFailed = true
                }
            }
        }
    }
    #else
    private var packageBinding: Binding<WorkspaceExportPackage?> {
        Binding(
            get: { coordinator.package },
            set: { if let package = $0 { coordinator.package = package } }
        )
    }
    #endif
}

private struct WorkspacePermanentDeletionView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(\.dismiss) private var dismiss
    var workspace: Workspace

    @State private var impact: WorkspaceDeletionImpact?
    @State private var confirmation = ""
    @State private var isLoadingImpact = true
    @State private var isDeleting = false
    @State private var errorMessage: String?
    @State private var exportCoordinator = WorkspaceExportCoordinator()
    @State private var isExportPresented = false

    private var canDelete: Bool {
        impact != nil
            && confirmation.trimmingCharacters(in: .whitespacesAndNewlines) == workspace.name
            && !isDeleting
            && !exportCoordinator.progress.isWorking
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label("Permanent deletion cannot be undone", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.red)

                    Text("Review what will be removed from \(workspace.name). Export a ZIP first if you need a backup.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    impactContent

                    Text(billing.commerceVisible
                        ? "Account, Billing, and required audit records are retained. Feedback previously associated with this workspace is detached from it."
                        : "Account and required audit records are retained. Feedback previously associated with this workspace is detached from it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Type \(workspace.name) to confirm")
                            .font(.subheadline.weight(.semibold))
                        TextField("Workspace name", text: $confirmation)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isDeleting)
                    }

                    if impact != nil, let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    Button("Export workspace", systemImage: "square.and.arrow.up") {
                        isExportPresented = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(isDeleting)

                    Button(role: .destructive) {
                        deleteWorkspace()
                    } label: {
                        HStack {
                            if isDeleting { ProgressView().controlSize(.small) }
                            Text(isDeleting ? "Deleting..." : "Delete Permanently")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!canDelete)
                }
                .padding(KTDesign.screenPadding)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("Delete Workspace")
            .ktInlineNavigationTitle()
            .interactiveDismissDisabled(isDeleting || exportCoordinator.progress.isWorking)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isDeleting || exportCoordinator.progress.isWorking)
                }
            }
            .task { await loadImpact() }
            .sheet(isPresented: $isExportPresented) {
                WorkspaceExportProgressView(workspace: workspace, coordinator: exportCoordinator)
                    .onAppear { exportCoordinator.start(workspace: workspace, api: store.api) }
            }
        }
    }

    @ViewBuilder
    private var impactContent: some View {
        if isLoadingImpact {
            HStack { ProgressView(); Text("Reviewing workspace data...") }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16))
        } else if let impact {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                WorkspaceImpactMetric("Members", impact.memberCount)
                WorkspaceImpactMetric("Boards", impact.boardCount)
                WorkspaceImpactMetric("Tasks", impact.taskCount)
                WorkspaceImpactMetric("Lists", impact.listCount)
                WorkspaceImpactMetric("List items", impact.listItemCount)
                WorkspaceImpactMetric("Attachments", impact.attachmentCount)
                WorkspaceImpactMetric("AI conversations", impact.aiConversationCount)
                WorkspaceImpactMetric("Reminders", impact.reminderCount)
            }
            Text("Attachment storage: \(BillingByteFormatter.string(fromByteCount: impact.attachmentBytes))")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(errorMessage ?? "Deletion details could not be loaded.")
                    .font(.subheadline)
                Button("Retry") { Task { await loadImpact() } }
                    .buttonStyle(.bordered)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func loadImpact() async {
        let account = store.accountSessionGeneration, operationAPI = store.api
        isLoadingImpact = true
        errorMessage = nil
        defer { if store.accountSessionGeneration == account { isLoadingImpact = false } }
        do {
            let result = try await operationAPI.getWorkspaceDeletionImpact(workspace.id)
            guard store.accountSessionGeneration == account else { return }
            impact = result
        } catch {
            guard store.accountSessionGeneration == account else { return }
            impact = nil
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private func deleteWorkspace() {
        guard canDelete else { return }
        let account = store.accountSessionGeneration
        isDeleting = true
        Task {
            guard store.accountSessionGeneration == account else { isDeleting = false; return }
            errorMessage = nil
            do {
                try await store.deleteWorkspacePermanently(workspace)
                guard store.accountSessionGeneration == account else { return }
                await billing.refreshOverview(forceRefresh: true)
                guard store.accountSessionGeneration == account else { return }
                dismiss()
            } catch {
                guard store.accountSessionGeneration == account else { return }
                errorMessage = APIError.userFacingMessage(for: error)
                isDeleting = false
            }
        }
    }
}

private struct WorkspaceImpactMetric: View {
    var label: String
    var value: Int

    init(_ label: String, _ value: Int) {
        self.label = label
        self.value = value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value.formatted()).font(.title3.weight(.bold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 14))
    }
}

#if canImport(UIKit)
private struct WorkspaceExportSaveSheet: View {
    @Environment(\.dismiss) private var dismiss
    var package: WorkspaceExportPackage

    var body: some View {
        WorkspaceDocumentPicker(package: package, completion: { dismiss() })
    }
}

private struct WorkspaceDocumentPicker: UIViewControllerRepresentable {
    var package: WorkspaceExportPackage
    var completion: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [package.fileURL], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: () -> Void
        init(completion: @escaping () -> Void) { self.completion = completion }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { completion() }
    }
}
#elseif os(macOS)
// Attach the panel to the export sheet's own window, even when several windows are open.
struct WorkspaceZipSaveButton: NSViewRepresentable {
    var present: (NSWindow) -> Void

    func makeNSView(context: Context) -> SaveButton {
        SaveButton(title: "Save ZIP…", target: nil, action: nil)
    }

    func updateNSView(_ button: SaveButton, context: Context) {
        button.target = button
        button.action = #selector(SaveButton.chooseDestination)
        button.present = present
    }

    final class SaveButton: NSButton {
        var present: ((NSWindow) -> Void)?

        @objc func chooseDestination() {
            if let window { present?(window) }
        }
    }
}
#endif

struct WorkspaceEditorView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Workspace
    @State private var isSaving = false
    @State private var writeError: String?
    #if os(macOS)
    private enum EditorField: Hashable { case name, description }
    @FocusState private var focusedField: EditorField?
    #endif
    let account: UInt
    let isNewPresentation: Bool

    init(workspace: Workspace, account: UInt) {
        _draft = State(initialValue: workspace)
        self.account = account; isNewPresentation = workspace.id == 0
    }

    private var isNew: Bool { draft.id == 0 }
    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedDescription: String { draft.description.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !trimmedName.isEmpty && trimmedName.count <= 160 && trimmedDescription.count <= 500
    }

    private var writeStatusMessage: String? {
        writeError ?? (store.discoveryWriteNeedsRefresh(kind: .workspace, id: draft.id, account: account)
            ? "The previous write was not confirmed. Recheck existing metadata; do not repeat an unconfirmed create." : nil)
    }

    var body: some View {
        editorContent
        .navigationTitle(isNewPresentation ? "New Workspace" : "Edit Workspace")
        .ktInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard !isSaving else { return }
                    isSaving = true
                    let originalDraft = draft
                    var workspace = draft
                    workspace.name = trimmedName
                    workspace.description = trimmedDescription
                    Task {
                        guard store.accountSessionGeneration == account else { isSaving = false; return }
                        if store.usesBoundedDiscoveryCatalogs {
                            let receipt = await store.saveDiscoveredWorkspace(workspace, account: account)
                            guard store.accountSessionGeneration == account else { return }
                            isSaving = false
                            if let receipt {
                                if DiscoveryEditorDraft.sameWorkspace(draft, originalDraft) { dismiss() }
                                else { draft.id = receipt.id }
                            } else { writeError = store.errorMessage ?? "The workspace could not be saved. Your draft is retained." }
                        } else { await store.saveWorkspace(workspace); isSaving = false; dismiss() }
                    }
                }
                .disabled(!canSave || isSaving || (store.usesBoundedDiscoveryCatalogs && !store.canWriteDiscovery(kind: .workspace, id: draft.id, account: account)))
            }
        }
    }

    @ViewBuilder
    private var editorContent: some View {
        #if os(macOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Name").font(.subheadline.weight(.semibold))
                    TextField("Workspace name", text: $draft.name)
                        .accessibilityLabel("Name")
                        .focused($focusedField, equals: .name)
                        .frame(minHeight: 28)
                        .ktDesktopInputSurface(isFocused: focusedField == .name)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Description").font(.subheadline.weight(.semibold))
                    TextField("Optional description", text: $draft.description, axis: .vertical)
                        .accessibilityLabel("Description")
                        .lineLimit(3...6)
                        .focused($focusedField, equals: .description)
                        .frame(minHeight: 72, alignment: .topLeading)
                        .ktDesktopInputSurface(isFocused: focusedField == .description)
                }
                LabeledContent("Role", value: draft.role)
                    .foregroundStyle(.secondary)
                editorHelp
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .background(Color.ktGroupedBackground)
        #else
        Form {
            Section("Workspace") {
                TextField("Name", text: $draft.name)
                    .ktWordsAutocapitalization()
                TextField("Description", text: $draft.description, axis: .vertical)
                    .lineLimit(3...6)
                LabeledContent("Role", value: draft.role)
            }

            Section {
                editorHelp
            }
        }
        #endif
    }

    @ViewBuilder
    private var editorHelp: some View {
        Text("Names can be up to 160 characters. Descriptions can be up to 500 characters.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        if let message = writeStatusMessage { Text(message).foregroundStyle(.orange) }
        if writeStatusMessage != nil, store.usesBoundedDiscoveryCatalogs, draft.id > 0 {
            Button("Recheck existing workspace") {
                let id = draft.id
                Task {
                    if await store.recheckDiscoveryWrite(kind: .workspace, id: id, account: account, workspace: 0) { writeError = nil }
                }
            }
            .frame(minHeight: 44).disabled(isSaving)
        }
    }
}
