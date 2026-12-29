import SwiftUI
import AuthenticationServices

enum MicrosoftTodoAccessTransitionAction: Equatable, Sendable {
    case load
    case clear

    static func resolve(_ access: BillingFeatureAccess) -> Self {
        access == .allowed ? .load : .clear
    }
}

struct MicrosoftTodoView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var todo = MicrosoftTodoStore()
    @State private var importTasks: [MicrosoftTodoTask] = []
    @State private var importViewport = MicrosoftTodoImportViewport()
    @State private var isFilterSheetPresented = false
    @State private var isDisconnectConfirmPresented = false

    var body: some View {
        @Bindable var todo = todo
        Group {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ScreenHeader(title: "Import from Microsoft To Do", subtitle: pageSubtitle) {
                        Button {
                            Task { await refreshTodoIfEntitled() }
                        } label: {
                            Image(systemName: todo.isRefreshing ? "hourglass" : "arrow.clockwise")
                                .font(.headline)
                                .frame(width: 44, height: 44)
                                .background(.regularMaterial, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(todo.isRefreshing || billing.microsoftTodoAccess != .allowed || todo.isUnavailable)
                        .accessibilityLabel("Refresh Microsoft To Do")
                    }

                    WorkspaceContextBar()

                    if billing.microsoftTodoAccess != .allowed {
                        connectionManagement
                            .padding(.horizontal, KTDesign.screenPadding)
                    }

                    switch billing.microsoftTodoAccess {
                    case .allowed:
                        if todo.isUnavailable {
                            warningPanel(todo.unavailableMessage, actionTitle: "Retry") {
                                guard billing.microsoftTodoAccess == .allowed else { return }
                                Task { await todo.load(api: store.api, force: true) }
                            }
                            .padding(.horizontal, KTDesign.screenPadding)
                        } else {
                            if todo.needsConnection {
                                connectCard
                                    .padding(.horizontal, KTDesign.screenPadding)
                            }

                            if todo.status?.isConnected == true {
                                connectionCard
                                    .padding(.horizontal, KTDesign.screenPadding)
                            }

                            if let error = todo.errorMessage {
                                warningPanel(error)
                                    .padding(.horizontal, KTDesign.screenPadding)
                            }

                            filterDeck
                                .padding(.horizontal, KTDesign.screenPadding)

                            importBar
                                .padding(.horizontal, KTDesign.screenPadding)

                            taskList
                                .padding(.horizontal, KTDesign.screenPadding)
                        }
                    case .requiresPersonal:
                        PersonalRequiredView(featureKey: "integrations.microsoft_todo") {
                            subscriptionPresentation.present(.microsoftTodo, commerceVisible: billing.commerceVisible)
                        }
                        .padding(.horizontal, KTDesign.screenPadding)
                    case .checking:
                        BillingAccessCheckingView(message: "Checking Microsoft To Do access with Kanban.")
                            .padding(.horizontal, KTDesign.screenPadding)
                    case .unavailable:
                        BillingUnavailableNotice(
                            message: billing.billingAvailabilityIssue?.message
                                ?? "Kanban could not verify Microsoft To Do access right now. Your account has not been changed."
                        ) {
                            await billing.refreshAccountBilling(forceRefresh: true)
                            if billing.microsoftTodoAccess == .allowed {
                                await todo.load(api: store.api, force: true)
                            }
                        }
                        .padding(.horizontal, KTDesign.screenPadding)
                    }
                }
                .padding(.bottom, KTDesign.scrollBottomPadding)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("Microsoft To Do")
            .ktInlineNavigationTitle()
            .refreshable {
                await refreshTodoIfEntitled()
                await refreshAnnouncementsIfSignedIn()
            }
            .task(id: billing.microsoftTodoAccess) {
                if billing.overviewState == .unresolved {
                    await billing.refreshAccountBilling(forceRefresh: false)
                }
                guard !Task.isCancelled else { return }
                if billing.microsoftTodoAccess == .allowed {
                    await todo.load(api: store.api)
                } else {
                    await todo.loadConnectionStatus(api: store.api)
                }
            }
            .onChange(of: billing.microsoftTodoAccess) { _, access in
                switch MicrosoftTodoAccessTransitionAction.resolve(access) {
                case .load:
                    break // The access-keyed task owns loading.
                case .clear:
                    todo.selectedTask = nil
                    importViewport.retirePresentation()
                    importTasks = []
                    isFilterSheetPresented = false
                    isDisconnectConfirmPresented = false
                }
            }
            .sheet(item: $todo.selectedTask) { task in
                MicrosoftTodoDetailSheet(
                    task: task,
                    isBusy: todo.completionBusyIds.contains(task.stableId),
                    onToggleCompleted: { isCompleted in
                        guard billing.microsoftTodoAccess == .allowed else {
                            todo.selectedTask = nil
                            return
                        }
                        Task { await todo.toggleCompleted(task, api: store.api, isCompleted: isCompleted) }
                    },
                    onImport: {
                        guard billing.microsoftTodoAccess == .allowed else {
                            todo.selectedTask = nil
                            return
                        }
                        presentImport([task])
                    }
                )
            }
            .sheet(isPresented: Binding(get: { !importTasks.isEmpty }, set: {
                if !$0 { importViewport.retirePresentation(); importTasks = [] }
            })) {
                MicrosoftTodoImportSheet(tasks: importTasks, todo: todo, importViewport: importViewport)
            }
            .sheet(isPresented: $isFilterSheetPresented) {
                MicrosoftTodoFilterSheet(todo: todo)
            }
            .alert("Disconnect Microsoft To Do?", isPresented: $isDisconnectConfirmPresented) {
                Button("Disconnect", role: .destructive) {
                    Task { await todo.disconnect(api: store.api) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Kanban Tasker will stop refreshing this Microsoft To Do account. Imported Kanban tasks stay in Kanban.")
            }
        }
    }

    private func presentImport(_ tasks: [MicrosoftTodoTask]) {
        importViewport.retirePresentation()
        importViewport = MicrosoftTodoImportViewport(); importTasks = tasks
    }

    private var pageSubtitle: String {
        let accountName = todo.accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accountName.isEmpty else {
            return "Beta"
        }
        return "Beta · \(accountName)"
    }

    private func refreshTodoIfEntitled() async {
        await billing.refreshAccountBilling(forceRefresh: true)
        guard billing.microsoftTodoAccess == .allowed else {
            await todo.loadConnectionStatus(api: store.api)
            return
        }
        await todo.refresh(api: store.api)
    }

    @ViewBuilder
    private var connectionManagement: some View {
        if todo.isLoadingConnection {
            ProgressView("Checking connection")
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if todo.status?.isConnected == true {
            connectionCard
        } else if todo.isUnavailable {
            warningPanel(todo.unavailableMessage, actionTitle: "Retry") {
                Task { await todo.loadConnectionStatus(api: store.api) }
            }
        } else if todo.status != nil {
            Text("No Microsoft To Do account connected.")
                .foregroundStyle(.secondary)
        }
        if let error = todo.errorMessage {
            warningPanel(error, actionTitle: "Retry") {
                Task { await todo.loadConnectionStatus(api: store.api) }
            }
        }
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    private var connectCard: some View {
        SectionPanel(title: "Connect Microsoft To Do", subtitle: "Allow Kanban Tasker to read To Do tasks and import them into Kanban.") {
            Button {
                guard billing.microsoftTodoAccess == .allowed else { return }
                let authenticationSession = webAuthenticationSession
                Task { @MainActor in
                    await todo.connect(api: store.api) { authorizeURL in
                        try await authenticationSession.authenticate(
                            using: authorizeURL,
                            callback: .customScheme("kanbantasker"),
                            preferredBrowserSession: .shared,
                            additionalHeaderFields: [:]
                        )
                    }
                }
            } label: {
                if todo.isConnecting {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Connecting Microsoft To Do")
                } else {
                    Label("Connect Microsoft To Do", systemImage: "shield.checkered")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(todo.isConnecting)
            Text("Kanban handles the Microsoft connection securely. The mobile app never calls Microsoft Graph directly.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var connectionCard: some View {
        SectionPanel(title: "Connection", subtitle: todo.status?.lastRefreshAt.map { "Last refreshed \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Microsoft To Do is connected.") {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(todo.accountName)
                        .font(.headline)
                    Text(billing.microsoftTodoAccess == .allowed
                         ? "Refresh, complete, and import To Do tasks."
                         : "You can disconnect this account without Personal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Button(role: .destructive) {
                isDisconnectConfirmPresented = true
            } label: {
                Label("Disconnect Microsoft To Do", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(todo.isDisconnecting)
        }
    }

    private func warningPanel(_ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Microsoft To Do unavailable")
                    .font(.headline)
            }
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }

    private var filterDeck: some View {
        @Bindable var todo = todo
        return FilterControlDeck {
            HStack(spacing: 10) {
                FilterSummaryButton(activeCount: todo.activeFilterCount) {
                    isFilterSheetPresented = true
                }
                TextField("Search To Do", text: $todo.query)
                    .textFieldStyle(.roundedBorder)
                    .ktNoAutocapitalization()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    MicrosoftTodoToggleChip(title: "Today", icon: "calendar", isOn: $todo.onlyToday)
                    MicrosoftTodoToggleChip(title: "Important", icon: "star.fill", isOn: $todo.onlyImportant)
                    MicrosoftTodoToggleChip(title: "Planned", icon: "calendar.badge.clock", isOn: $todo.onlyPlanned)
                    MicrosoftTodoToggleChip(title: "Completed", icon: "checkmark.circle", isOn: $todo.showCompleted)
                }
            }
        }
    }

    private var importBar: some View {
        SectionPanel(title: "Import to Kanban", subtitle: todo.statusMessage ?? "\(todo.filteredTasks.count) tasks visible") {
            HStack(spacing: 10) {
                Text(todo.selectedTasks.isEmpty ? "No tasks selected" : "\(todo.selectedTasks.count) selected")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.ktSecondaryGroupedBackground, in: Capsule())
                Spacer()
                Button("Clear") {
                    todo.clearSelection()
                }
                .disabled(todo.selectedTasks.isEmpty)
                Button {
                    guard billing.microsoftTodoAccess == .allowed else { return }
                    presentImport(todo.selectedTasks)
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(todo.selectedTasks.isEmpty || billing.microsoftTodoAccess != .allowed)
            }
        }
    }

    @ViewBuilder
    private var taskList: some View {
        if todo.isLoading {
            SectionPanel(title: "Tasks", subtitle: "Loading Microsoft To Do") {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
            }
        } else if todo.filteredTasks.isEmpty {
            SectionPanel(title: "Tasks") {
                EmptyStateView(
                    icon: "checklist",
                    title: "No Microsoft To Do tasks here",
                    message: "Refresh or adjust filters to browse tasks you can import."
                )
                .frame(maxWidth: .infinity)
            }
        } else {
            SectionPanel(title: "Tasks", subtitle: "\(todo.filteredTasks.count) visible") {
                LazyVStack(spacing: 10) {
                    ForEach(todo.filteredTasks, id: \.stableId) { task in
                        MicrosoftTodoTaskRow(
                            task: task,
                            isSelected: todo.selectedTaskIds.contains(task.stableId),
                            isBusy: todo.completionBusyIds.contains(task.stableId),
                            onOpen: {
                                guard billing.microsoftTodoAccess == .allowed else { return }
                                todo.selectedTask = task
                            },
                            onImport: {
                                guard billing.microsoftTodoAccess == .allowed else { return }
                                presentImport([task])
                            },
                            onSelected: { selected in
                                guard billing.microsoftTodoAccess == .allowed else { return }
                                todo.toggleBulkSelection(task, isSelected: selected)
                            },
                            onCompleted: { completed in
                                guard billing.microsoftTodoAccess == .allowed else { return }
                                Task { await todo.toggleCompleted(task, api: store.api, isCompleted: completed) }
                            }
                        )
                    }
                }
            }
        }
    }
}

struct MicrosoftTodoTaskRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var task: MicrosoftTodoTask
    var isSelected: Bool
    var isBusy: Bool
    var onOpen: () -> Void
    var onImport: () -> Void
    var onSelected: (Bool) -> Void
    var onCompleted: (Bool) -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Button {
                        onCompleted(!task.isCompleted)
                    } label: {
                        Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(task.isCompleted ? .green : .secondary)
                            .frame(width: 32, height: 32)
                            .ktMinimumInteractionTarget()
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityLabel(task.isCompleted ? "Mark To Do task incomplete" : "Mark To Do task complete")
                    .accessibilityValue(task.title.isEmpty ? "Untitled To Do task" : task.title)
                    .help(task.isCompleted ? "Mark To Do task incomplete" : "Mark To Do task complete")

                    VStack(alignment: .leading, spacing: 7) {
                        Text(task.title.isEmpty ? "Untitled To Do task" : task.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .strikethrough(task.isCompleted)
                            .lineLimit(3)
                        if let body = task.body?.nilIfBlank {
                            Text(body)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        metadata

                        if dynamicTypeSize.isAccessibilitySize {
                            HStack {
                                Spacer(minLength: 0)
                                secondaryActions
                            }
                        }
                    }

                    if !dynamicTypeSize.isAccessibilitySize {
                        Spacer(minLength: 6)
                        secondaryActions
                    }
                }
            }
            .padding(12)
            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                    .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color.secondary.opacity(0.18), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var metadata: some View {
        // FlowLayout uses ideal chip widths. Stack larger accessibility labels
        // instead so long list names stay within the card's actual width.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(FlowLayout(spacing: 6))
        return layout {
            Label(task.externalListName.isEmpty ? "Tasks" : task.externalListName, systemImage: "list.bullet")
            if let dueAt = task.dueAt {
                Label(TaskDateGrouping.metadataDueText(dueAt), systemImage: "calendar")
            }
            if task.isImportant {
                Label("Important", systemImage: "star.fill")
            }
            if task.checklistCount > 0 {
                Label("\(task.completedChecklistCount)/\(task.checklistCount)", systemImage: "checklist")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var secondaryActions: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(spacing: 8))
        return layout {
            Button(action: onImport) {
                Image(systemName: "square.and.arrow.down")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Import \(task.title)")
            .help("Import into Kanban Tasker")

            Button {
                onSelected(!isSelected)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.title3.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .ktMinimumInteractionTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Deselect \(task.title)" : "Select \(task.title)")
            .help(isSelected ? "Deselect task" : "Select task")
        }
    }
}

private struct MicrosoftTodoToggleChip: View {
    var title: String
    var icon: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(isOn ? Color.accentColor.opacity(0.18) : Color.ktSecondaryGroupedBackground, in: Capsule())
                .foregroundStyle(isOn ? Color.accentColor : .primary)
                .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
    }
}

struct MicrosoftTodoFilterSheet: View {
    @Bindable var todo: MicrosoftTodoStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("List") {
                    Picker("List", selection: $todo.selectedListId) {
                        Text("All lists").tag("all")
                        ForEach(todo.lists, id: \.externalListId) { list in
                            Text(list.displayName).tag(list.externalListId)
                        }
                    }
                }
                Section("Filters") {
                    Toggle("Today", isOn: $todo.onlyToday)
                    Toggle("Important", isOn: $todo.onlyImportant)
                    Toggle("Planned", isOn: $todo.onlyPlanned)
                    Toggle("Show completed", isOn: $todo.showCompleted)
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("To Do Filters")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 320, idealHeight: 420, maximumHeight: 600)
    }
}

struct MicrosoftTodoDetailSheet: View {
    var task: MicrosoftTodoTask
    var isBusy: Bool
    var onToggleCompleted: (Bool) -> Void
    var onImport: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ScreenHeader(title: task.title.isEmpty ? "To Do task" : task.title, subtitle: task.externalListName)

                    SectionPanel(title: "Details") {
                        if let body = task.body?.nilIfBlank {
                            Text(body)
                                .foregroundStyle(.secondary)
                        }
                        DetailRow(label: "Status", value: task.isCompleted ? "Completed" : "Not started", icon: "checkmark.circle")
                        if task.isImportant {
                            DetailRow(label: "Importance", value: "Important", icon: "star.fill")
                        }
                        if let start = task.startAt {
                            DetailRow(label: "Starts", value: start.formatted(date: .abbreviated, time: .shortened), icon: "calendar")
                        }
                        if let due = task.dueAt {
                            DetailRow(label: "Due", value: due.formatted(date: .abbreviated, time: .shortened), icon: "calendar.badge.clock")
                        }
                        if let reminder = task.reminderAt {
                            DetailRow(label: "Reminder", value: reminder.formatted(date: .abbreviated, time: .shortened), icon: "bell")
                        }
                        if task.checklistCount > 0 {
                            DetailRow(label: "Checklist", value: "\(task.completedChecklistCount)/\(task.checklistCount)", icon: "checklist")
                        }
                    }
                    .padding(.horizontal, KTDesign.screenPadding)

                    VStack(spacing: 12) {
                        Button {
                            onToggleCompleted(!task.isCompleted)
                        } label: {
                            Label(task.isCompleted ? "Reopen To Do task" : "Complete To Do task", systemImage: task.isCompleted ? "arrow.uturn.backward" : "checkmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)

                        Button {
                            dismiss()
                            onImport()
                        } label: {
                            Label("Import to Kanban", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                }
                .padding(.bottom, 30)
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("To Do Task")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 560, maximumWidth: 720,
                               minimumHeight: 360, idealHeight: 560, maximumHeight: 760)
    }
}

private struct DetailRow: View {
    var label: String
    var value: String
    var icon: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                if !dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(label).fixedSize()
                        Spacer(minLength: 12)
                        Text(value).foregroundStyle(.secondary).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(label)
                    Text(value)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MicrosoftTodoImportSheet: View {
    var tasks: [MicrosoftTodoTask]
    @Bindable var todo: MicrosoftTodoStore
    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(\.dismiss) private var dismiss
    @State private var workspaceId = 0
    @State private var boardId = 0
    @State private var columnName = ""
    @State private var priority = Priority.none.rawValue
    @State private var mapImportantToHigh = true
    @State private var preserveDates = true
    @State private var boards: [Board] = []
    @State private var columns: [KanbanColumn] = []
    @State private var isLoadingTargets = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    let importViewport: MicrosoftTodoImportViewport
    @State private var destinationPicker: ImportDestinationPicker?
    @State private var importOperation = UUID()
    @State private var importAcknowledged = false

    private enum ImportDestinationPicker: String, Identifiable {
        case workspace, board, column
        var id: String { rawValue }
    }
    private var usesHostedDestinations: Bool { store.isSignedIn && store.configuration.authMode != .localDevelopment }
    private var importOwner: String {
        "\(store.configuration.apiBaseURL.absoluteString):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration):\(store.accountSessionGeneration)"
    }
    private var hostedOptions: MicrosoftTodoAddOptions {
        MicrosoftTodoAddOptions(workspaceId: importViewport.workspaces.selected?.id ?? 0,
            boardId: importViewport.destination.boards.selected?.id ?? 0,
            columnName: importViewport.destination.columns.selected?.columnName ?? "",
            priority: priority, mapImportantToHigh: mapImportantToHigh, preserveDates: preserveDates)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    Text(tasks.count == 1 ? tasks[0].title : "\(tasks.count) Microsoft To Do tasks")
                        .font(.headline)
                    Text("Import creates independent Kanban tasks. Future edits in Kanban and Microsoft To Do stay separate.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Destination") {
                    if usesHostedDestinations {
                        hostedDestinationFields
                    } else {
                        Picker("Workspace", selection: $workspaceId) {
                            ForEach(store.workspaces) { workspace in
                                Text(workspace.name).tag(workspace.id)
                            }
                        }
                        Picker("Board", selection: $boardId) {
                            ForEach(boards) { board in
                                Text(board.name).tag(board.id)
                            }
                        }
                        Picker("Column", selection: $columnName) {
                            ForEach(columns, id: \.id) { column in
                                Text(column.columnName).tag(column.columnName)
                            }
                        }
                    }
                }
                Section("Task options") {
                    Picker("Priority", selection: $priority) {
                        ForEach(Priority.allCases) { priority in
                            Text(priority.rawValue).tag(priority.rawValue)
                        }
                    }
                    Toggle("Map important tasks to High", isOn: $mapImportantToHigh)
                    Toggle("Preserve dates and reminders", isOn: $preserveDates)
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle(tasks.count == 1 ? "Import Task" : "Import Tasks")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismissImport() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "Importing" : "Import") {
                        if usesHostedDestinations { startHostedImport() }
                        else { Task { await importNow() } }
                    }
                    .disabled(
                        isImporting
                            || isLoadingTargets
                            || (usesHostedDestinations ? !canImportHosted : workspaceId <= 0 || boardId <= 0 || columnName.isEmpty)
                            || billing.microsoftTodoAccess != .allowed
                    )
                }
            }
            .task(id: importOwner) {
                guard billing.microsoftTodoAccess == .allowed else {
                    dismissImport()
                    return
                }
                if usesHostedDestinations {
                    let owner = importOwner, account = store.accountSessionGeneration, operationAPI = store.api
                    await importViewport.load(api: operationAPI, owner: owner, workspaceID: store.selectedWorkspaceId,
                        boardID: store.selectedBoardId > 0 ? store.selectedBoardId : nil, ensureOwner: {
                            guard store.accountSessionGeneration == account, importOwner == owner,
                                  billing.microsoftTodoAccess == .allowed else { throw CancellationError() }
                        })
                } else { configureInitialTarget(); await loadBoards() }
            }
            .onChange(of: billing.microsoftTodoAccess) { _, access in
                if access != .allowed {
                    dismissImport()
                }
            }
            .onChange(of: workspaceId) { _, _ in
                if !usesHostedDestinations { Task { await loadBoards() } }
            }
            .onChange(of: boardId) { _, _ in
                if !usesHostedDestinations { Task { await loadColumns() } }
            }
            .onChange(of: importOwner) { _, _ in
                importViewport.close(); destinationPicker = nil; isImporting = false; errorMessage = nil
                importAcknowledged = false; importOperation = UUID()
            }
            .onChange(of: importViewport.hasLostAuthority) { _, denied in if denied { destinationPicker = nil } }
            .sheet(item: $destinationPicker) { hostedPicker($0) }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 560, maximumWidth: 720,
                               minimumHeight: 420, idealHeight: 620, maximumHeight: 780)
    }

    private var canImportHosted: Bool {
        !importAcknowledged && !importViewport.hasLostAuthority && !importViewport.isLoading &&
            !importViewport.destination.isLoading && importViewport.destination.errorMessage == nil &&
            hostedOptions.workspaceId > 0 && hostedOptions.boardId > 0 && !hostedOptions.columnName.isEmpty
    }

    @ViewBuilder private var hostedDestinationFields: some View {
        Button { destinationPicker = .workspace } label: {
            LabeledContent("Workspace", value: importViewport.workspaces.selected?.name ?? "Choose workspace").frame(minHeight: 44)
        }.disabled(isImporting)
        Button { destinationPicker = .board } label: {
            LabeledContent("Board", value: importViewport.destination.boards.selected?.name ?? "Choose board").frame(minHeight: 44)
        }.disabled(isImporting || importViewport.workspaces.selected == nil)
        Button { destinationPicker = .column } label: {
            LabeledContent("Column", value: importViewport.destination.columns.selected?.columnName ?? "Choose column").frame(minHeight: 44)
        }.disabled(isImporting || importViewport.destination.boards.selected == nil)
        if importViewport.isLoading || importViewport.destination.isLoading { ProgressView("Loading destinations") }
        if let message = importViewport.errorMessage {
            Text(message).foregroundStyle(.orange)
            Button("Refresh destinations") {
                let owner = importOwner, account = store.accountSessionGeneration, operationAPI = store.api
                Task {
                    await importViewport.load(api: operationAPI, owner: owner, workspaceID: hostedOptions.workspaceId,
                        boardID: hostedOptions.boardId, ensureOwner: {
                            guard importOwner == owner, store.accountSessionGeneration == account,
                                  billing.microsoftTodoAccess == .allowed else { throw CancellationError() }
                        })
                }
            }.frame(minHeight: 44).disabled(isImporting)
        }
    }

    @ViewBuilder private func hostedPicker(_ picker: ImportDestinationPicker) -> some View {
        let lease = importViewport.selectionOwner
        let destinationOwner = importViewport.destination.selectionOwner
        switch picker {
        case .workspace:
            EditorCatalogPickerSheet(title: "Workspaces", choices: importViewport.workspaces, name: { $0.name },
                selectedID: importViewport.workspaces.selected?.id,
                reload: { search, force in _ = await importViewport.loadWorkspaces(query: search,
                    selectedID: importViewport.workspaces.selected?.id, force: force) },
                select: { workspace in
                    let choice = importViewport.workspaces.selectionIdentity
                    Task { if importViewport.owns(lease), importViewport.workspaces.selectionIdentity == choice { await importViewport.chooseWorkspace(workspace) } }
                },
                synchronizeFailures: { importViewport.synchronizeFailures() }, ownsSelection: { importViewport.owns(lease) })
        case .board:
            EditorCatalogPickerSheet(title: "Boards", choices: importViewport.destination.boards, name: { $0.name },
                selectedID: importViewport.destination.boards.selected?.id,
                reload: { search, force in _ = await importViewport.destination.loadBoards(query: search,
                    selectedID: importViewport.destination.boards.selected?.id, force: force) },
                select: { board in
                    let choice = importViewport.destination.boards.selectionIdentity
                    Task { if importViewport.owns(lease), importViewport.destination.ownsSelection(destinationOwner),
                              importViewport.destination.boards.selectionIdentity == choice { await importViewport.chooseBoard(board) } }
                },
                synchronizeFailures: { importViewport.synchronizeFailures() },
                ownsSelection: { importViewport.owns(lease) && importViewport.destination.ownsSelection(destinationOwner) })
        case .column:
            EditorCatalogPickerSheet(title: "Columns", choices: importViewport.destination.columns, name: { $0.columnName },
                selectedID: importViewport.destination.columns.selected?.id,
                reload: { search, force in _ = await importViewport.destination.loadColumns(
                    boardID: hostedOptions.boardId, name: hostedOptions.columnName, query: search, force: force) },
                select: { _ in }, synchronizeFailures: { importViewport.synchronizeFailures() },
                ownsSelection: { importViewport.owns(lease) && importViewport.destination.ownsSelection(destinationOwner) })
        }
    }

    private func startHostedImport() {
        guard !isImporting, canImportHosted, billing.microsoftTodoAccess == .allowed else { return }
        let owner = importOwner, account = store.accountSessionGeneration, lease = importViewport.selectionOwner
        let options = hostedOptions, submitted = tasks, operationAPI = store.api, operation = importOperation
        let columnID = importViewport.destination.columns.selected?.id
        isImporting = true; errorMessage = nil
        Task {
            defer { if importOwner == owner, importOperation == operation { isImporting = false } }
            guard importOwner == owner, importViewport.owns(lease), billing.microsoftTodoAccess == .allowed,
                  await importViewport.proveDestination(options) else { return }
            let receipt = await todo.importOwnedTasks(submitted, options: options, api: operationAPI,
                owner: owner, operation: operation, ensureOwner: {
                    guard importOwner == owner, store.accountSessionGeneration == account,
                          importViewport.owns(lease), hostedOptions == options,
                          importViewport.destination.columns.selected?.id == columnID,
                          billing.microsoftTodoAccess == .allowed else { throw CancellationError() }
                })
            if case .acknowledged(let succeeded, _, _) = receipt, succeeded > 0, importOwner == owner {
                store.acknowledgeTodoImport(account: account, workspace: options.workspaceId, board: options.boardId)
            }
            guard importOwner == owner, importViewport.owns(lease), importOperation == operation else { return }
            switch receipt {
            case .acknowledged(_, let failed, let message):
                importAcknowledged = true; errorMessage = failed > 0 ? message : nil
                if failed == 0, hostedOptions == options { dismissImport() }
            case .unconfirmed(let message): importAcknowledged = true; errorMessage = message
            case .rejected(let message): errorMessage = message
            case .superseded: break
            }
        }
    }

    private func dismissImport() {
        importViewport.retirePresentation(); destinationPicker = nil; dismiss()
    }

    private func configureInitialTarget() {
        if workspaceId == 0 {
            workspaceId = store.selectedWorkspaceId > 0 ? store.selectedWorkspaceId : store.workspaces.first?.id ?? 0
        }
    }

    private func loadBoards() async {
        guard billing.microsoftTodoAccess == .allowed, workspaceId > 0 else { return }
        isLoadingTargets = true
        defer { isLoadingTargets = false }
        do {
            boards = workspaceId == store.selectedWorkspaceId ? store.boards : try await store.api.getBoards(workspaceId: workspaceId)
            guard billing.microsoftTodoAccess == .allowed else { return }
            if boardId == 0 || !boards.contains(where: { $0.id == boardId }) {
                boardId = boards.first?.id ?? 0
            }
            await loadColumns()
        } catch {
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private func loadColumns() async {
        guard billing.microsoftTodoAccess == .allowed,
              workspaceId > 0,
              boardId > 0 else { return }
        do {
            columns = workspaceId == store.selectedWorkspaceId
                ? store.columnsByBoard[boardId] ?? []
                : try await store.api.getColumns(boardId: boardId, workspaceId: workspaceId)
            guard billing.microsoftTodoAccess == .allowed else { return }
            if columnName.isEmpty || !columns.contains(where: { $0.columnName == columnName }) {
                columnName = columns.first?.columnName ?? ""
            }
        } catch {
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private func importNow() async {
        guard billing.microsoftTodoAccess == .allowed else {
            dismissImport()
            return
        }
        isImporting = true
        defer { isImporting = false }
        let options = MicrosoftTodoAddOptions(
            workspaceId: workspaceId,
            boardId: boardId,
            columnName: columnName,
            priority: priority,
            mapImportantToHigh: mapImportantToHigh,
            preserveDates: preserveDates
        )
        let didImport = await todo.importTasks(tasks, options: options, api: store.api)
        guard billing.microsoftTodoAccess == .allowed else { return }
        if didImport {
            if workspaceId == store.selectedWorkspaceId {
                await store.refresh()
            }
            dismissImport()
        } else {
            errorMessage = todo.errorMessage
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
