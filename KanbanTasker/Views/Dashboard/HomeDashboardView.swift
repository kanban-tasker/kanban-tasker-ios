import SwiftUI

struct HomeDashboardView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @State private var viewport = HomeAgendaViewport()
    @State private var scrollHomeID: String?
    @State private var taskToMove: KanbanTask?
    @State private var firstBoardRoute: BoardEditorRoute?
    @State private var homeContextIdentity: String?
    @State private var selectedFocus: TodayFocus = .all
    @State private var contentViewportHeight: CGFloat = 0
    @State private var dashboardHeaderHeight: CGFloat = 0
    // Mutation receipts reconcile cached rows quietly; only an explicit refresh
    // owns the header/toolbar spinner and its temporary interaction state.
    @State private var isUserRefreshing = false
    @AppStorage(AgendaDetailPreference.today) private var detailedTasks = false

    private var agendaEnabled: Bool { store.showAgendaAcrossWorkspaces }
    private var showsWorkspaceContext: Bool { agendaEnabled }
    private var agendaError: String? {
        viewport.errorMessage ?? viewport.tasks.values.first(where: { $0.errorMessage != nil })?.errorMessage
            ?? viewport.listItems?.errorMessage
    }
    private var resultsPresentation: TodayResultsPresentation {
        TodayResultsPresentation(hasSummary: viewport.summary != nil,
            isLoading: viewport.isLoading, hasError: agendaError != nil)
    }
    private var awaitsFirstSummary: Bool {
        resultsPresentation.awaitsFirstSummary(isSignedIn: store.isSignedIn)
    }
    private var todayBuckets: TodayTaskBuckets {
        return TodayTaskBuckets(tasks: store.activeTasks())
    }
    private var today: [KanbanTask] {
        store.isSignedIn ? viewport.tasks[.dueToday]?.items ?? [] : todayBuckets.dueToday
    }
    private var overdue: [KanbanTask] {
        store.isSignedIn ? viewport.tasks[.attention]?.items ?? [] : todayBuckets.attention
    }
    private var upcoming: [KanbanTask] {
        store.isSignedIn ? viewport.tasks[.upcoming]?.items ?? [] : todayBuckets.upcoming
    }
    private var highPriority: [KanbanTask] {
        store.isSignedIn ? viewport.tasks[.highPriority]?.items ?? [] : todayBuckets.highPriority
    }
    private var listItemsDueToday: [TaskListItem] {
        if store.isSignedIn { return viewport.listItems?.items ?? [] }
        return store.listItemsByList.values
            .flatMap { $0 }
            .filter { !$0.isCompleted && TaskDateGrouping.isToday($0.dueAt) }
            .sorted { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
    }
    private var allFocusCount: Int {
        store.isSignedIn ? viewport.summary?.homeCounts.allFocusCount ?? 0 : deduplicatedTodayTasks.count + listItemsDueToday.count
    }
    private var deduplicatedTodayTasks: [KanbanTask] {
        var seen = Set<TodayTaskKey>()
        var tasks: [KanbanTask] = []
        for task in today + overdue + upcoming + highPriority {
            let key = TodayTaskKey(workspaceId: task.workspaceId ?? store.selectedWorkspaceId, taskId: task.id)
            guard seen.insert(key).inserted else { continue }
            tasks.append(task)
        }
        return tasks
    }
    private var hasAnyAllSectionContent: Bool {
        allFocusCount > 0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 18) {
                        #if os(macOS)
                        ScreenHeader(title: "Today", subtitle: "Due work, priority, and next actions.") {
                            HStack(spacing: 10) {
                                KoraShortcutButton()
                                Button {
                                    store.startTask()
                                } label: {
                                    Label("Task", systemImage: "plus")
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .buttonStyle(.borderedProminent)
                                .frame(minWidth: 104)
                                .disabled(!store.canStartTask)
                            }
                        }
                        #else
                        TodayTouchHeader {
                            TodayTouchActions(
                                isRefreshing: store.isSignedIn ? isUserRefreshing : store.isLoading,
                                canStartTask: store.canStartTask,
                                refresh: { Task { await refreshContent() } },
                                startTask: { store.startTask() })
                        }
                        #endif

                        WorkspaceContextBar()

                        if agendaEnabled || (agendaError != nil && viewport.summary != nil) {
                            VStack(alignment: .leading, spacing: 8) {
                                AgendaScopePill(isAllWorkspaces: agendaEnabled)
                                if let agendaError, viewport.summary != nil {
                                    AgendaWarningView(message: agendaError)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, KTDesign.screenPadding)
                        }

                        if !awaitsFirstSummary {
                            TodaySummaryStrip(selection: $selectedFocus, items: [
                                .init(focus: .dueToday, title: "Today", value: count(for: .dueToday), icon: "calendar.badge.clock", tint: .blue),
                                .init(focus: .attention, title: "Overdue", value: count(for: .attention), icon: "exclamationmark.triangle", tint: .red),
                                .init(focus: .highPriority, title: "High", value: count(for: .highPriority), icon: "flame", tint: .orange),
                                .init(focus: .upcoming, title: "Upcoming", value: count(for: .upcoming), icon: "sparkles", tint: .green)
                            ])
                            .padding(.horizontal, KTDesign.screenPadding)

                            HStack(spacing: 8) {
                                TodayFocusFilter(selection: $selectedFocus, items: focusItems)
                                AgendaDetailMenu(detailed: $detailedTasks)
                                    .fixedSize()
                                    .padding(.trailing, KTDesign.screenPadding)
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dashboardHeaderHeight = $0 }

                    LazyVStack(spacing: 22) {
                        focusedSection
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, awaitsFirstSummary ? 0 : KTDesign.scrollBottomPadding)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // SwiftUI already proposes the scroll container inside the
                // navigation/tab safe areas. Subtracting its content insets
                // again makes the remaining loading region too short.
                geometry.containerSize.height
            } action: { _, height in
                contentViewportHeight = height
            }
            .scrollPosition(id: $scrollHomeID)
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                updateVisibleRows(Set(ids))
            }
            .ktFloatingTabInset()
            .background(Color.ktGroupedBackground)
            .ktInlineNavigationTitle()
            .onChange(of: store.selectedTask?.id) { updateEditorPins() }
            .onChange(of: taskToMove?.id) { updateEditorPins() }
            .onChange(of: scrollHomeID) { updateEditorPins() }
            .sheet(item: $taskToMove) { task in MoveTaskSheet(task: task) }
            .sheet(item: $firstBoardRoute) { $0.editor }
            .onChange(of: store.selectedWorkspaceId) { firstBoardRoute = nil }
            .onChange(of: accountIdentity) { firstBoardRoute = nil }
            .refreshable { await refreshContent() }
            #if os(macOS)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        Task { await refreshContent() }
                    } label: {
                        ZStack {
                            Image(systemName: "arrow.clockwise")
                                .opacity((!store.isSignedIn && store.isLoading) || isUserRefreshing ? 0 : 1)
                            if (!store.isSignedIn && store.isLoading) || isUserRefreshing {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .frame(width: 18, height: 18)
                    }
                    .accessibilityLabel("Refresh Today")
                    .help("Refresh Today")
                }
            }
            #endif
        }
        // NavigationStack may replace its root content when a split window opens.
        // The dashboard owns the viewport, not the outgoing scroll view.
        .task(id: agendaRefreshID) {
            await loadAgendaIfNeeded()
        }
        .onDisappear { viewport.close() }
    }

    private var focusItems: [TodayFocusFilter.Item] {
        TodayFocus.allCases.map { focus in
            TodayFocusFilter.Item(focus: focus, count: count(for: focus))
        }
    }

    @ViewBuilder
    private var focusedSection: some View {
        if awaitsFirstSummary {
            VStack(spacing: 12) {
                if resultsPresentation.showsInitialLoading {
                    ProgressView("Loading Today")
                        .accessibilityIdentifier("TodayInitialLoading")
                } else {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Today couldn’t be loaded")
                        .font(.headline)
                    if let agendaError {
                        Text(agendaError)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if resultsPresentation.showsRetry { retryButton }
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, minHeight: TodayResultsPresentation.remainingContentHeight(
                viewportHeight: contentViewportHeight, headerHeight: dashboardHeaderHeight, spacing: 18))
        } else {
            firstBoardPrompt
            switch selectedFocus {
            case .all:
                allSections
            case .dueToday:
                taskSection(title: "Due today", emptyMessage: "No tasks are due today.", tasks: today, section: .dueToday)
            case .listItems:
                dueListItemsSection()
            case .attention:
                taskSection(title: "Needs attention", emptyMessage: "Nothing is overdue.", tasks: overdue, section: .attention)
            case .upcoming:
                taskSection(title: "Upcoming", emptyMessage: "No upcoming due tasks this week.", tasks: upcoming, section: .upcoming)
            case .highPriority:
                taskSection(title: "High priority", emptyMessage: "No high-priority tasks are open.", tasks: highPriority, section: .highPriority)
            }
            if resultsPresentation.showsRetry { retryButton }
        }
    }

    @ViewBuilder
    private var firstBoardPrompt: some View {
        if store.canOfferFirstBoard {
            VStack(spacing: 10) {
                Text("Create a board in \(store.selectedWorkspaceName) to start adding tasks.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button {
                    guard store.canOfferFirstBoard else { return }
                    firstBoardRoute = .create(in: store)
                } label: {
                    Label("Create your first board", systemImage: "plus").frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("today-create-first-board")
            }
            .padding(.vertical)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var allSections: some View {
        if hasAnyAllSectionContent {
            if count(for: .dueToday) > 0 {
                taskSection(title: "Due today", emptyMessage: "No tasks are due today.", tasks: today, section: .dueToday)
            }
            if count(for: .listItems) > 0 {
                dueListItemsSection(title: "Lists")
            }
            if count(for: .attention) > 0 {
                taskSection(title: "Needs attention", emptyMessage: "Nothing is overdue.", tasks: overdue, section: .attention)
            }
            if count(for: .upcoming) > 0 {
                taskSection(title: "Upcoming", emptyMessage: "No upcoming due tasks this week.", tasks: upcoming, section: .upcoming)
            }
            if count(for: .highPriority) > 0 {
                taskSection(title: "High priority", emptyMessage: "No high-priority tasks are open.", tasks: highPriority, section: .highPriority)
            }
        } else if !store.canOfferFirstBoard {
            TodayAllEmptyState()
        }
    }

    private func taskSection(
        title: String,
        emptyMessage: String,
        tasks: [KanbanTask],
        section: HomeTaskSection
    ) -> TaskListSection {
        let owner = contextIdentity
        return TaskListSection(
            title: title,
            emptyMessage: emptyMessage,
            tasks: tasks,
            store: store,
            style: .compact,
            detailed: detailedTasks,
            showsWorkspaceContext: showsWorkspaceContext,
            displayLimit: 8,
            totalCount: store.isSignedIn ? viewport.summary?.homeCounts.count(for: section) : nil,
            onMoveTask: store.isSignedIn ? { taskToMove = $0 } : nil,
            isLoading: viewport.tasks[section]?.isLoading ?? viewport.isLoading,
            onMutationCompleted: { Task { await loadAgendaIfNeeded(force: true) } },
            onAcknowledgedRemoval: store.isSignedIn ? { task in
                guard owner == contextIdentity, store.isSignedIn else { return }
                retireAcknowledgedTask(task)
            } : nil,
            canStartMutation: store.isSignedIn ? { owner == contextIdentity && store.isSignedIn } : nil,
            reloadWorkspaceAfterMutation: !store.isSignedIn,
            usesScrollTargets: store.isSignedIn,
            scrollTargetNamespace: store.isSignedIn ? namespace(section: section) : nil
        )
    }

    private func dueListItemsSection(title: String = "List items due today") -> ListItemsDueTodaySection {
        let toggle: ((TaskListItem) -> Void)?
        if store.isSignedIn { toggle = { item in toggleHomeListItem(item) } }
        else { toggle = nil }
        let fullCount: Int? = store.isSignedIn ? viewport.summary?.homeCounts.listItemsDueTodayCount : nil
        let targetNamespace: String? = store.isSignedIn ? listNamespace : nil
        return ListItemsDueTodaySection(
            title: title,
            items: listItemsDueToday,
            store: store,
            showsWorkspaceContext: showsWorkspaceContext,
            displayLimit: 8,
            totalCount: fullCount,
            isLoading: viewport.listItems?.isLoading ?? viewport.isLoading,
            scrollTargetNamespace: targetNamespace,
            pendingItemIDs: viewport.pendingListItemIDs,
            onToggle: toggle
        )
    }

    private func count(for focus: TodayFocus) -> Int {
        if store.isSignedIn {
            guard let counts = viewport.summary?.homeCounts else { return 0 }
            return switch focus {
            case .all: counts.allFocusCount
            case .dueToday: counts.dueTodayCount
            case .listItems: counts.listItemsDueTodayCount
            case .attention: counts.attentionCount
            case .upcoming: counts.upcomingCount
            case .highPriority: counts.highPriorityCount
            }
        }
        return switch focus {
        case .all:
            allFocusCount
        case .dueToday:
            today.count
        case .listItems:
            listItemsDueToday.count
        case .attention:
            overdue.count
        case .upcoming:
            upcoming.count
        case .highPriority:
            highPriority.count
        }
    }

    private var agendaRefreshID: String {
        "\(accountIdentity):\(store.isSignedIn):\(store.showAgendaAcrossWorkspaces):\(store.selectedWorkspaceId):\(TimeZone.current.identifier):\(store.taskDataRevision)"
    }

    private func refreshContent() async {
        guard !isUserRefreshing else { return }

        isUserRefreshing = true
        defer { isUserRefreshing = false }

        if !store.isSignedIn { await store.refresh() }
        await refreshAnnouncementsIfSignedIn()
        await loadAgendaIfNeeded(force: true)
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    private var accountIdentity: String {
        "\(store.configuration.apiBaseURL.absoluteString):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration)"
    }

    private var contextIdentity: String {
        "\(accountIdentity):\(store.showAgendaAcrossWorkspaces):\(store.selectedWorkspaceId):\(TimeZone.current.identifier)"
    }

    private func namespace(section: HomeTaskSection) -> String { "\(contextIdentity):task:\(section.rawValue)" }
    private var listNamespace: String { "\(contextIdentity):list-item:today" }

    private var retryButton: some View {
        let deadlines = [viewport.retryAt, viewport.listItems?.retryAt] + viewport.tasks.values.map(\.retryAt)
        return AgendaRetryButton(retryAt: deadlines.compactMap { $0 }.max(), isLoading: viewport.isLoading,
                          label: "Retry Today results") {
            Task { await loadAgendaIfNeeded(force: true) }
        }
    }

    private func loadAgendaIfNeeded(force: Bool = false, automatic: Bool = false) async {
        guard store.isSignedIn else {
            viewport.close()
            homeContextIdentity = nil
            scrollHomeID = nil
            taskToMove = nil
            viewport.pendingListItemIDs = []
            return
        }
        if homeContextIdentity != contextIdentity {
            homeContextIdentity = contextIdentity
            scrollHomeID = nil
            taskToMove = nil
            viewport.pendingListItemIDs = []
        }

        if !automatic && (force || viewport.summary == nil) {
            store.refreshAgendaChecklistPreviews()
        }

        await viewport.refresh(api: store.api, scope: agendaEnabled ? .all : .current,
            workspaceID: store.selectedWorkspaceId, timeZoneID: TimeZone.current.identifier,
            revision: store.taskDataRevision, accountIdentity: accountIdentity, force: force, automatic: automatic)
        restoreRetiredScrollID()
        updateEditorPins()
    }

    private func updateVisibleRows(_ visible: Set<String>) {
        for (section, window) in viewport.tasks {
            let prefix = namespace(section: section)
            window.visibleTaskID = visibleItemID(window.items, prefix: prefix, visible: visible)
            if window.visibleTaskID != nil {
                Task {
                    await window.continueAtViewport()
                    if viewport.needsAutomaticRebase() { await loadAgendaIfNeeded(force: true, automatic: true) }
                }
            }
        }
        if let window = viewport.listItems {
            window.visibleTaskID = visibleItemID(window.items, prefix: listNamespace, visible: visible)
            if window.visibleTaskID != nil {
                Task {
                    await window.continueAtViewport()
                    if viewport.needsAutomaticRebase() { await loadAgendaIfNeeded(force: true, automatic: true) }
                }
            }
        }
        updateEditorPins()
    }

    private func visibleItemID<Item: Identifiable>(_ items: [Item], prefix: String, visible: Set<String>) -> Int? where Item.ID == Int {
        var firstVisible: Int?
        for item in items {
            let target = "\(prefix):\(item.id)"
            guard visible.contains(target) else { continue }
            if target == scrollHomeID { return item.id }
            if firstVisible == nil { firstVisible = item.id }
        }
        return firstVisible
    }

    private func updateEditorPins() {
        for (section, window) in viewport.tasks {
            var pins = Set([store.selectedTask?.id, taskToMove?.id].compactMap { $0 })
            if let row = window.items.first(where: { "\(namespace(section: section)):\($0.id)" == scrollHomeID }) { pins.insert(row.id) }
            window.pinnedTaskIDs = pins
        }
        if let window = viewport.listItems {
            var pins = viewport.pendingListItemIDs
            if let row = window.items.first(where: { "\(listNamespace):\($0.id)" == scrollHomeID }) { pins.insert(row.id) }
            window.pinnedTaskIDs = pins
        }
    }

    private func toggleHomeListItem(_ item: TaskListItem) {
        guard !viewport.pendingListItemIDs.contains(item.id) else { return }
        let owner = contextIdentity
        viewport.pendingListItemIDs.insert(item.id)
        updateEditorPins()
        Task {
            guard owner == contextIdentity, store.isSignedIn else { return }
            let saved = await store.toggleListItem(item, reloadCollection: false)
            guard owner == contextIdentity else { return }
            viewport.pendingListItemIDs.remove(item.id)
            updateEditorPins()
            if saved {
                if let window = viewport.listItems {
                    let neighbor = window.retireAcknowledgedItem(item.id)
                    if scrollHomeID == "\(listNamespace):\(item.id)" {
                        scrollHomeID = neighbor.map { "\(listNamespace):\($0)" }
                    }
                }
                updateEditorPins()
                await loadAgendaIfNeeded(force: true)
            }
        }
    }

    private func retireAcknowledgedTask(_ task: KanbanTask) {
        for (section, window) in viewport.tasks {
            let neighbor = window.retireAcknowledgedItem(task.id)
            let prefix = namespace(section: section)
            if scrollHomeID == "\(prefix):\(task.id)" { scrollHomeID = neighbor.map { "\(prefix):\($0)" } }
        }
        updateEditorPins()
    }

    private func restoreRetiredScrollID() {
        guard let current = scrollHomeID else { return }
        for (section, window) in viewport.tasks {
            let prefix = namespace(section: section)
            if current.hasPrefix("\(prefix):"), !window.items.contains(where: { "\(prefix):\($0.id)" == current }) {
                scrollHomeID = window.restorationID.map { "\(prefix):\($0)" }
                return
            }
        }
        if let window = viewport.listItems, current.hasPrefix("\(listNamespace):"),
           !window.items.contains(where: { "\(listNamespace):\($0.id)" == current }) {
            scrollHomeID = window.restorationID.map { "\(listNamespace):\($0)" }
        }
    }
}

private enum TodayFocus: String, CaseIterable, Identifiable {
    case all
    case dueToday
    case listItems
    case attention
    case upcoming
    case highPriority

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            "All"
        case .dueToday:
            "Due today"
        case .listItems:
            "Lists"
        case .attention:
            "Attention"
        case .upcoming:
            "Upcoming"
        case .highPriority:
            "High"
        }
    }

    var icon: String {
        switch self {
        case .all:
            "square.grid.2x2"
        case .dueToday:
            "calendar.badge.clock"
        case .listItems:
            "checklist"
        case .attention:
            "exclamationmark.triangle"
        case .upcoming:
            "sparkles"
        case .highPriority:
            "flame"
        }
    }

    var tint: Color {
        switch self {
        case .all:
            .blue
        case .dueToday:
            .blue
        case .listItems:
            .green
        case .attention:
            .red
        case .upcoming:
            .teal
        case .highPriority:
            .orange
        }
    }
}

private struct TodayTaskKey: Hashable {
    var workspaceId: Int
    var taskId: Int
}

private struct TodayAllEmptyState: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.green)
            Text("Nothing needs attention today.")
                .font(.headline)
            Text("Due work, list items, upcoming tasks, and high-priority work will appear here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(.separator.opacity(0.25), lineWidth: 1)
        }
    }
}

private struct TodayFocusFilter: View {
    struct Item: Identifiable {
        var focus: TodayFocus
        var count: Int

        var id: TodayFocus { focus }
    }

    @Binding var selection: TodayFocus
    var items: [Item]

    var body: some View {
        ZStack(alignment: .trailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        focusButton(item)
                    }
                }
                .padding(.horizontal, KTDesign.screenPadding)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            LinearGradient(
                colors: [
                    Color.ktGroupedBackground.opacity(0),
                    Color.ktGroupedBackground
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 36)
            .allowsHitTesting(false)
        }
    }

    private func focusButton(_ item: Item) -> some View {
        let isSelected = selection == item.focus

        return Button {
            withAnimation(.snappy) {
                selection = item.focus
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: item.focus.icon)
                    .font(.caption.weight(.bold))
                Text(item.focus.title)
                    .font(.subheadline.weight(.semibold))
                Text("\(item.count)")
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? .white.opacity(0.92) : .secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .foregroundStyle(isSelected ? .white : item.focus.tint)
            .background(
                isSelected ? item.focus.tint : Color.ktSecondaryGroupedBackground,
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .stroke(item.focus.tint.opacity(isSelected ? 0 : 0.22), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("\(item.focus.title), \(item.count)")
    }
}

private struct TodaySummaryStrip: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @Binding var selection: TodayFocus
    struct Item: Identifiable {
        var id: TodayFocus { focus }
        var focus: TodayFocus
        var title: String
        var value: Int
        var icon: String
        var tint: Color
    }

    var items: [Item]

    var body: some View {
        Group {
            if horizontalSizeClass == .compact {
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8)
                ], spacing: 8) {
                    ForEach(items) { item in
                        itemView(item)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        itemView(item)
                    }
                }
            }
        }
    }

    private func itemView(_ item: Item) -> some View {
        let selected = selection == item.focus
        return Button {
            selection = selected ? .all : item.focus
        } label: {
            card(item, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(String(item.value))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "Show all results" : "Filter today’s results")
    }

    private func card(_ item: Item, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: item.icon)
                    .font(.caption.weight(.bold))
                    .frame(width: 16)
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(item.tint)
            Text("\(item.value)")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(item.tint.opacity(selected ? 1 : 0.18), lineWidth: selected ? 2 : 1)
        }
    }
}

private struct ListItemsDueTodaySection: View {
    var title = "List items due today"
    var items: [TaskListItem]
    var store: WorkspaceStore
    var showsWorkspaceContext = false
    var displayLimit: Int? = 8
    var totalCount: Int? = nil
    var isLoading = false
    var scrollTargetNamespace: String? = nil
    var pendingItemIDs: Set<Int> = []
    var onToggle: ((TaskListItem) -> Void)? = nil
    @State private var isExpanded = false

    private var visibleItems: [TaskListItem] {
        guard let displayLimit, !isExpanded else { return items }
        return Array(items.prefix(displayLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text("\(totalCount ?? items.count) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if items.isEmpty {
                Text(isLoading ? "Loading list items" : "No list items are due today.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(visibleItems) { item in
                        ListItemDueTodayRow(item: item, context: listContext(item)) {
                            if let onToggle { onToggle(item) }
                            else { Task { await store.toggleListItem(item) } }
                        }
                        .disabled(pendingItemIDs.contains(item.id))
                        .modifier(AgendaScrollTargetIdentity(namespace: scrollTargetNamespace, itemID: item.id))
                    }

                    if let displayLimit, items.count > displayLimit {
                        Button {
                            withAnimation(.snappy) {
                                isExpanded.toggle()
                            }
                        } label: {
                            Text(isExpanded ? "Show less" : (totalCount ?? items.count) > items.count ? "Show more" : "Show all \(items.count)")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .scrollTargetLayout(isEnabled: scrollTargetNamespace != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func listContext(_ item: TaskListItem) -> String {
        let listName: String
        if store.usesBoundedDiscoveryCatalogs {
            listName = item.listName ?? "List"
        } else {
            listName = item.listName ?? store.taskLists.first { $0.id == item.listId }?.name ?? "List"
        }
        return TaskWorkspaceContextPolicy.contextualName(
            listName,
            workspaceName: item.workspaceName,
            showsWorkspaceContext: showsWorkspaceContext
        )
    }
}

private struct ListItemDueTodayRow: View {
    var item: TaskListItem
    var context: String
    var onToggle: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.headline)
                    .foregroundStyle(item.isCompleted ? .green : .secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.isCompleted ? "Mark incomplete" : "Mark complete")

            VStack(alignment: .leading, spacing: 5) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                Label(context, systemImage: "checklist")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let dueAt = item.dueAt {
                    Label(TaskDateGrouping.metadataDueText(dueAt), systemImage: "calendar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.separator.opacity(0.28), lineWidth: 1)
        }
    }
}
