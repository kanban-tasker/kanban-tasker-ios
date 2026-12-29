import SwiftUI
#if os(iOS)
import UIKit
#endif

struct MyPlateView: View {
    @AppStorage(AgendaDetailPreference.myPlate) private var detailedTasks = false
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var query = ""
    @State private var boardId = 0
    @State private var priority = "All"
    @State private var includeArchived = false
    @State private var grouping: MyPlateGrouping = .due
    @State private var viewport = MyPlateAgendaViewport()
    @State private var presentation = MyPlateOwnedPresentation()
    @State private var plateContextIdentity: String?
    @State private var plateViewportHeight: CGFloat = 0
    @State private var plateHeaderHeight: CGFloat = 0
    @FocusState private var isTaskSearchFocused: Bool

    private var isFilterSheetPresented: Bool {
        get { presentation.isFilterPresented }
        nonmutating set { presentation.isFilterPresented = newValue }
    }
    private var selectedBoardChoice: MyPlateBoardChoice? {
        get { presentation.selectedBoardChoice }
        nonmutating set { presentation.selectedBoardChoice = newValue }
    }
    private var scrollPlateID: String? {
        get { presentation.scrollID }
        nonmutating set { presentation.scrollID = newValue }
    }
    private var taskToMove: KanbanTask? {
        get { presentation.taskToMove }
        nonmutating set { presentation.taskToMove = newValue }
    }

    private var activeTasks: [KanbanTask] {
        store.tasks.filter { includeArchived || $0.isActive }
    }

    private var filterBoards: [Board] {
        store.boards
    }

    private var agendaError: String? {
        viewport.errorMessage ?? viewport.tasks.values.first(where: { $0.errorMessage != nil })?.errorMessage
    }
    private var matchingCount: Int { store.isSignedIn ? viewport.summary?.matchingCount ?? 0 : filteredTasks.count }
    private var sourceCount: Int { store.isSignedIn ? viewport.summary?.totalCount ?? 0 : activeTasks.count }
    private var resultsPresentation: MyPlateResultsPresentation {
        MyPlateResultsPresentation(hasSummary: !store.isSignedIn || viewport.summary != nil,
                                   isLoading: viewport.isLoading, hasError: agendaError != nil)
    }

    private var activeFilterCount: Int {
        (boardId == 0 ? 0 : 1) +
        (priority == "All" ? 0 : 1) +
        (includeArchived ? 1 : 0)
    }

    private var filteredTasks: [KanbanTask] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return activeTasks
            .filter { boardId == 0 || $0.boardId == boardId }
            .filter { priority == "All" || $0.effectivePriority.rawValue == priority }
            .filter {
                search.isEmpty ||
                $0.title.lowercased().contains(search) ||
                ($0.description ?? "").lowercased().contains(search) ||
                ($0.tags ?? "").lowercased().contains(search) ||
                ($0.columnName ?? $0.category).lowercased().contains(search) ||
                boardName(for: $0).lowercased().contains(search) ||
                ($0.workspaceName ?? "").lowercased().contains(search)
            }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)
    }

    private var groupedTasks: [(String, [KanbanTask])] {
        switch grouping {
        case .due:
            return dueGroups(filteredTasks)
        case .board:
            return sortedGroups(Dictionary(grouping: filteredTasks, by: { boardName(for: $0) }))
        case .priority:
            return Priority.allCases.compactMap { priority in
                let tasks = filteredTasks.filter { $0.effectivePriority == priority }
                return tasks.isEmpty ? nil : (priority.rawValue, tasks)
            }
        case .column:
            return sortedGroups(Dictionary(grouping: filteredTasks, by: { $0.columnName ?? $0.category }))
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    plateHeader
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { plateHeaderHeight = $0 }

                    LazyVStack(spacing: 22) {
                        if store.isSignedIn && viewport.summary == nil {
                            VStack(spacing: 12) {
                                if resultsPresentation.showsInitialLoading {
                                    ProgressView("Loading My Plate")
                                        .accessibilityIdentifier("MyPlateInitialLoading")
                                } else {
                                    Text("My Plate results are unavailable.").foregroundStyle(.secondary)
                                }
                                if resultsPresentation.showsRetry { retryButton }
                            }
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity, minHeight: MyPlateResultsPresentation.remainingContentHeight(
                                viewportHeight: plateViewportHeight, headerHeight: plateHeaderHeight))
                            .contentShape(Rectangle())
                            .simultaneousGesture(TapGesture().onEnded { dismissTaskSearchKeyboard() })
                        } else if matchingCount == 0 {
                            EmptyStateView(icon: "tray", title: "No tasks found", message: "Adjust filters or add a task.")
                                .frame(minHeight: 320)
                                .contentShape(Rectangle())
                                .simultaneousGesture(TapGesture().onEnded {
                                    dismissTaskSearchKeyboard()
                                })
                        } else if store.isSignedIn {
                            if viewport.hasEarlier { groupBoundary(backward: true) }
                            ForEach(viewport.groups) { group in
                                boundedTaskSection(group)
                                    .contentShape(Rectangle())
                                    .simultaneousGesture(TapGesture().onEnded { dismissTaskSearchKeyboard() })
                            }
                            if viewport.hasMore { groupBoundary(backward: false) }
                        } else {
                            ForEach(groupedTasks, id: \.0) { group in
                                TaskListSection(
                                    title: group.0,
                                    emptyMessage: "No tasks in this group.",
                                    tasks: group.1,
                                    store: store,
                                    style: .compact,
                                    detailed: detailedTasks,
                                    showsWorkspaceContext: store.showAgendaAcrossWorkspaces,
                                    displayLimit: 12
                                )
                                .contentShape(Rectangle())
                                .simultaneousGesture(TapGesture().onEnded {
                                    dismissTaskSearchKeyboard()
                                })
                            }
                        }
                        if store.isSignedIn, viewport.summary != nil, resultsPresentation.showsRetry {
                            retryButton
                        }
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, store.isSignedIn && viewport.summary == nil ? 0 : KTDesign.scrollBottomPadding)
                }
            }
            .scrollPosition(id: $presentation.scrollID)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height
            } action: { _, height in
                plateViewportHeight = height
            }
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { ids in
                updateVisibleRows(Set(ids))
            }
            .ktFloatingTabInset()
            .ktInteractiveKeyboardDismiss()
            .background(Color.ktGroupedBackground)
            #if os(macOS)
            .focusedSceneValue(\.focusWorkspaceSearch, PageSearchCommand(
                route: .init(page: .plate), focus: $isTaskSearchFocused))
            #endif
            .ktInlineNavigationTitle()
            // Cached-row reconciliation is quiet. Explicit pull-to-refresh uses
            // the native refreshable indicator; initial/error states stay below.
            .task(id: agendaRefreshID) {
                await loadAgendaIfNeeded()
            }
            .refreshable {
                if !store.isSignedIn { await store.refresh() }
                await refreshAnnouncementsIfSignedIn()
                await loadAgendaIfNeeded(force: true)
            }
            .sheet(isPresented: $presentation.isFilterPresented) {
                MyPlateFilterSheet(
                    boards: filterBoards,
                    boardId: $boardId,
                    priority: $priority,
                    includeArchived: $includeArchived,
                    selectedBoardChoice: $presentation.selectedBoardChoice,
                    selection: viewport.query,
                    isLoadingSummary: resultsPresentation.showsInitialLoading,
                    accountIdentity: accountIdentity,
                    usesPaging: store.isSignedIn
                )
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $presentation.taskToMove) { task in MoveTaskSheet(task: task) }
            .onChange(of: viewport.hasLostAuthority) { presentation.reconcileAuthority(viewport) }
            .onChange(of: store.selectedTask?.id) { updateEditorPins() }
            .onChange(of: taskToMove?.id) { updateEditorPins() }
            .onChange(of: scrollPlateID) { updateEditorPins() }
            .onDisappear { viewport.close() }
            .overlay {
                if !store.isSignedIn && store.isLoading && store.tasks.isEmpty {
                    ProgressView("Loading tasks")
                        .padding(18)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }

    private var plateHeader: some View {
        VStack(spacing: 10) {
            ScreenHeader(title: "My Plate", subtitle: resultsPresentation.subtitle(matching: matchingCount, total: sourceCount)) {
                HStack(spacing: 10) {
                    KoraShortcutButton()
                    HeaderAddButton(title: "Add task", isDisabled: !store.canStartTask) { store.startTask() }
                }
            }
            WorkspaceContextBar()
            if store.showAgendaAcrossWorkspaces || agendaError != nil {
                VStack(alignment: .leading, spacing: 8) {
                    AgendaScopePill(isAllWorkspaces: store.showAgendaAcrossWorkspaces)
                    if let agendaError { AgendaWarningView(message: agendaError) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, KTDesign.screenPadding)
            }
            summaryStrip
                .padding(.horizontal, KTDesign.screenPadding)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { dismissTaskSearchKeyboard() })
            filters.padding(.horizontal, KTDesign.screenPadding)
        }
    }

    private var summaryStrip: some View {
        (dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))) {
            WorkQueuePill(title: "Open", value: store.isSignedIn ? viewport.summary?.openCount : activeTasks.filter(\.isActive).count, isLoading: resultsPresentation.showsInitialLoading, tint: .blue)
            WorkQueuePill(title: "Overdue", value: store.isSignedIn ? viewport.summary?.overdueCount : activeTasks.filter { TaskDateGrouping.isOverdue($0) }.count, isLoading: resultsPresentation.showsInitialLoading, tint: .red)
            WorkQueuePill(title: "High", value: store.isSignedIn ? viewport.summary?.highCount : activeTasks.filter { $0.effectivePriority == .high }.count, isLoading: resultsPresentation.showsInitialLoading, tint: .orange)
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    searchField.frame(minWidth: 220)
                    filterActions.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    searchField
                    filterActions
                }
            }

            if activeFilterCount > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if boardId != 0 {
                            FilterChip(title: boardName(forBoardId: boardId), systemImage: "rectangle.3.group") {
                                dismissTaskSearchKeyboard()
                                boardId = 0
                            }
                        }
                        if priority != "All" {
                            FilterChip(title: priority, systemImage: "flag.fill") {
                                dismissTaskSearchKeyboard()
                                priority = "All"
                            }
                        }
                        if includeArchived {
                            FilterChip(title: "Archived", systemImage: "archivebox") {
                                dismissTaskSearchKeyboard()
                                includeArchived = false
                            }
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
    }

    private var filterActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { filterButtons }
            VStack(alignment: .leading, spacing: 4) { filterButtons }
        }
    }

    @ViewBuilder private var filterButtons: some View {
        FilterSummaryButton(activeCount: activeFilterCount) {
            dismissTaskSearchKeyboard()
            isFilterSheetPresented = true
        }
        .frame(minHeight: 44)
        Menu {
            Picker("Group by", selection: $grouping) {
                ForEach(MyPlateGrouping.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(grouping.rawValue, systemImage: "rectangle.3.group")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Group by")
        .accessibilityValue(grouping.rawValue)
        .help("Group tasks by due date, board, priority or column")
        .onChange(of: grouping) { dismissTaskSearchKeyboard() }
        AgendaDetailMenu(detailed: $detailedTasks)
    }

    @ViewBuilder
    private var searchField: some View {
        #if os(macOS)
        searchFieldContent
            .focusEffectDisabled()
            .ktDesktopInputSurface(
                isFocused: isTaskSearchFocused,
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
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(.separator.opacity(0.18), lineWidth: 1)
            }
        #endif
    }

    private var searchFieldContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search tasks", text: $query)
                .ktNoAutocapitalization()
                .focused($isTaskSearchFocused)
                .submitLabel(.search)
                .onSubmit {
                    dismissTaskSearchKeyboard()
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear task search")
            }
        }
    }

    private var agendaRefreshID: String {
        "\(screenIdentity):\(store.isSignedIn):\(store.taskDataRevision)"
    }

    private var accountIdentity: String {
        "\(store.configuration.apiBaseURL.absoluteString):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration)"
    }
    private var contextIdentity: String {
        "\(accountIdentity):\(store.showAgendaAcrossWorkspaces):\(store.selectedWorkspaceId):\(TimeZone.current.identifier)"
    }
    private var screenIdentity: String { "\(contextIdentity):\(selection.selectionIdentity)" }
    private var selection: MyPlatePageQuery {
        MyPlatePageQuery(scope: store.showAgendaAcrossWorkspaces ? .all : .current,
            workspaceID: store.selectedWorkspaceId, asOf: Date(), timeZoneID: TimeZone.current.identifier,
            query: query, boardID: boardId == 0 ? nil : boardId,
            priority: priority == "All" ? "" : priority, includeArchived: includeArchived, grouping: grouping)
    }
    private func namespace(_ key: String) -> String {
        let presentationID = viewport.groups.first(where: { $0.key == key })?.id ?? key
        return "\(screenIdentity):group:\(presentationID)"
    }
    private func boundaryID(backward: Bool) -> String { "\(screenIdentity):boundary:\(backward)" }

    private var retryButton: some View {
        let deadlines = [viewport.retryAt] + viewport.tasks.values.map(\.retryAt)
        return AgendaRetryButton(retryAt: deadlines.compactMap { $0 }.max(), isLoading: viewport.isLoading,
                                 label: "Retry My Plate results") {
            Task { await loadAgendaIfNeeded(force: true) }
        }
    }

    private func loadAgendaIfNeeded(force: Bool = false, automatic: Bool = false) async {
        guard store.isSignedIn else {
            viewport.close(); plateContextIdentity = nil; presentation.clear()
            return
        }
        if plateContextIdentity != contextIdentity {
            if plateContextIdentity != nil { boardId = 0; selectedBoardChoice = nil }
            plateContextIdentity = contextIdentity; presentation.clear()
        }

        if !automatic && (force || viewport.summary == nil) {
            store.refreshAgendaChecklistPreviews()
        }

        await viewport.refresh(api: store.api, selection: selection, revision: store.taskDataRevision,
            accountIdentity: accountIdentity, force: force, automatic: automatic)
        presentation.reconcileAuthority(viewport)
        restoreRetiredScrollID()
        updateEditorPins()
    }

    private func boundedTaskSection(_ group: MyPlateDisplayGroup) -> TaskListSection {
        let owner = screenIdentity
        return TaskListSection(title: group.title, emptyMessage: "No tasks in this group.",
            tasks: viewport.tasks[group.key]?.items ?? [], store: store, style: .compact,
            detailed: detailedTasks,
            showsWorkspaceContext: store.showAgendaAcrossWorkspaces, displayLimit: 12,
            totalCount: group.totalCount, onMoveTask: { taskToMove = $0 },
            isLoading: viewport.tasks[group.key]?.isLoading ?? viewport.isLoading,
            onMutationCompleted: { Task { await loadAgendaIfNeeded(force: true) } },
            onAcknowledgedRemoval: { task in
                guard owner == screenIdentity, store.isSignedIn else { return }
                // Archive remains a member when explicitly included; deletion is
                // reconciled by the pinned membership proof during refresh.
                if !includeArchived { retireAcknowledgedTask(task) }
            }, canStartMutation: { owner == screenIdentity && store.isSignedIn },
            reloadWorkspaceAfterMutation: false, usesScrollTargets: true,
            scrollTargetNamespace: namespace(group.key))
    }

    private func groupBoundary(backward: Bool) -> some View {
        LazyVStack {
            ProgressView().frame(maxWidth: .infinity,
                minHeight: MyPlateHeaderRunway.height(viewportHeight: plateViewportHeight))
                .id(boundaryID(backward: backward))
        }.scrollTargetLayout()
    }

    private func updateVisibleRows(_ visible: Set<String>) {
        guard store.isSignedIn else { return }
        var visibleKeys = Set<String>()
        for group in viewport.groups {
            guard let window = viewport.tasks[group.key] else { continue }
            let prefix = namespace(group.key)
            let visibleRows = window.items.filter { visible.contains("\(prefix):\($0.id)") }
            window.visibleTaskID = visibleRows.first(where: { "\(prefix):\($0.id)" == scrollPlateID })?.id ?? visibleRows.first?.id
            if window.visibleTaskID != nil {
                visibleKeys.insert(group.key)
                let first = visibleRows.first.flatMap { row in window.items.firstIndex { $0.id == row.id } }
                let last = visibleRows.last.flatMap { row in window.items.firstIndex { $0.id == row.id } }
                let continuation = MyPlateTaskContinuation.direction(rowCount: window.items.count,
                    firstVisibleIndex: first, lastVisibleIndex: last, hasEarlier: window.hasEarlier, hasMore: window.hasMore)
                Task {
                    switch continuation {
                    case .previous: await window.loadPrevious()
                    case .next: await window.loadNext()
                    case .none: break
                    }
                    if viewport.needsAutomaticRecovery() { await loadAgendaIfNeeded(force: true, automatic: true) }
                }
            }
        }
        viewport.visibleGroupKeys = visibleKeys
        updateEditorPins()
        if visible.contains(boundaryID(backward: true)) {
            Task {
                await viewport.loadPreviousGroups()
                if viewport.needsAutomaticRecovery() { await loadAgendaIfNeeded(force: true, automatic: true) }
            }
        } else if visible.contains(boundaryID(backward: false)) {
            Task {
                await viewport.loadNextGroups()
                if viewport.needsAutomaticRecovery() { await loadAgendaIfNeeded(force: true, automatic: true) }
            }
        }
    }

    private func updateEditorPins() {
        for (key, window) in viewport.tasks {
            var pins = Set([store.selectedTask?.id, taskToMove?.id].compactMap { $0 })
            if let row = window.items.first(where: { "\(namespace(key)):\($0.id)" == scrollPlateID }) { pins.insert(row.id) }
            window.pinnedTaskIDs = pins
        }
    }

    private func retireAcknowledgedTask(_ task: KanbanTask) {
        for (key, window) in viewport.tasks {
            let neighbor = window.retireAcknowledgedItem(task.id)
            if scrollPlateID == "\(namespace(key)):\(task.id)" { scrollPlateID = neighbor.map { "\(namespace(key)):\($0)" } }
            if window.visibleTaskID == nil { viewport.visibleGroupKeys.remove(key) }
        }
        updateEditorPins()
    }

    private func restoreRetiredScrollID() {
        guard let current = scrollPlateID else { return }
        for group in viewport.groups {
            let prefix = namespace(group.key)
            guard current.hasPrefix("\(prefix):"), let window = viewport.tasks[group.key] else { continue }
            if !window.items.contains(where: { "\(prefix):\($0.id)" == current }) {
                scrollPlateID = window.restorationID.map { "\(prefix):\($0)" }
            }
            return
        }
        for (retired, next) in viewport.retiredPresentationNeighbors {
            let prefix = "\(screenIdentity):group:\(retired):"
            guard current.hasPrefix(prefix), let group = viewport.groups.first(where: { $0.id == next }),
                  let row = viewport.tasks[group.key]?.items.first else { continue }
            scrollPlateID = "\(namespace(group.key)):\(row.id)"
            return
        }
    }

    private func dismissTaskSearchKeyboard() {
        isTaskSearchFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    private func boardName(for task: KanbanTask) -> String {
        if let boardName = task.boardName, !boardName.isEmpty {
            return task.workspaceName.map { "\($0) - \(boardName)" } ?? boardName
        }
        return boardName(forBoardId: task.boardId)
    }

    private func boardName(forBoardId id: Int) -> String {
        if store.isSignedIn {
            if let selectedBoardChoice, selectedBoardChoice.id == id { return selectedBoardChoice.displayLabel }
            return "Selected board"
        }
        guard let board = filterBoards.first(where: { $0.id == id }) else {
            return store.boardName(for: id)
        }
        if let workspaceName = board.workspaceName, !workspaceName.isEmpty {
            return "\(workspaceName) - \(board.name)"
        }
        return board.name
    }

    private func dueGroups(_ tasks: [KanbanTask]) -> [(String, [KanbanTask])] {
        let groups: [(String, [KanbanTask])] = [
            ("Overdue", tasks.filter { TaskDateGrouping.isOverdue($0) }),
            ("Today", tasks.filter { TaskDateGrouping.isToday($0.displayDueDate()) }),
            ("Upcoming", tasks.filter { TaskDateGrouping.isUpcoming($0) }),
            ("Later", tasks.filter { task in
                guard task.isActive, let dueAt = task.displayDueDate() else { return false }
                return !TaskDateGrouping.isOverdue(task) && !TaskDateGrouping.isToday(dueAt) && !TaskDateGrouping.isUpcoming(task)
            }),
            ("Unscheduled", tasks.filter { $0.dueAt == nil })
        ]
        return groups.compactMap { $0.1.isEmpty ? nil : ($0.0, $0.1) }
    }

    private func sortedGroups(_ groups: [String: [KanbanTask]]) -> [(String, [KanbanTask])] {
        groups
            .map { ($0.key, $0.value.sorted(by: TaskDateGrouping.compareDueThenPriority)) }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }
}

struct MyPlateFilterSheet: View {
    var boards: [Board]
    @Binding var boardId: Int
    @Binding var priority: String
    @Binding var includeArchived: Bool
    @Binding var selectedBoardChoice: MyPlateBoardChoice?
    var selection: MyPlatePageQuery?
    var isLoadingSummary: Bool
    var accountIdentity: String
    var usesPaging: Bool
    @Environment(WorkspaceStore.self) private var store
    @State private var choices = MyPlateBoardChoices()
    @State private var scrollBoardID: Int?
    @Environment(\.dismiss) private var dismiss

    private var boardRequestID: String? {
        guard usesPaging, let selection, let version = selection.collectionVersion, !version.isEmpty else { return nil }
        return "\(accountIdentity):\(selection.scope.rawValue):\(selection.workspaceID ?? 0):\(version)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    FilterSheetRow(title: "Board", systemImage: "rectangle.3.group") {
                        if usesPaging {
                            Text(selectedBoardChoice?.displayLabel ?? (boardId == 0 ? "All boards" : "Selected board"))
                                .foregroundStyle(.secondary)
                        } else {
                        Picker("Board", selection: $boardId) {
                            Text("All boards").tag(0)
                            ForEach(boards) { board in
                                Text(board.workspaceName.map { "\($0) - \(board.name)" } ?? board.name).tag(board.id)
                            }
                        }
                        .labelsHidden()
                        }
                    }

                    if usesPaging { boardChoices }

                    FilterSheetRow(title: "Priority", systemImage: "flag") {
                        Picker("Priority", selection: $priority) {
                            Text("All priorities").tag("All")
                            ForEach(Priority.allCases) { item in
                                Text(item.rawValue).tag(item.rawValue)
                            }
                        }
                        .labelsHidden()
                    }

                    Toggle(isOn: $includeArchived) {
                        Label("Include archived", systemImage: "archivebox")
                    }
                } footer: {
                    Text("Filters narrow My Plate without changing your boards or tasks.")
                }

                Section {
                    Button("Reset filters") {
                        boardId = 0
                        selectedBoardChoice = nil
                        priority = "All"
                        includeArchived = false
                    }
                    .disabled(boardId == 0 && priority == "All" && !includeArchived)
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("Filters")
            .ktInlineNavigationTitle()
            .task(id: boardRequestID) {
                guard !Task.isCancelled else { return }
                guard boardRequestID != nil, let selection else {
                    choices.close()
                    return
                }
                await choices.load(api: store.api, query: selection, accountIdentity: accountIdentity,
                    selectedID: boardId, retainedSelection: selectedBoardChoice)
                guard !Task.isCancelled else { return }
                if let selected = choices.selected, selected.id == boardId { selectedBoardChoice = selected }
                else if choices.window?.authorityDenied == true || choices.errorMessage != nil { selectedBoardChoice = nil }
            }
            .onDisappear { choices.close() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 420, idealHeight: 560, maximumHeight: 760)
    }

    private var boardChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("All boards") { boardId = 0; selectedBoardChoice = nil; choices.choose(nil) }
            if let selection, selection.collectionVersion?.isEmpty == false {
                boardChoiceResults(for: selection)
            } else if isLoadingSummary {
                loadingBoards
            } else {
                Text("Board choices couldn’t be loaded. Close Filters and retry My Plate.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var loadingBoards: some View {
        ProgressView("Loading boards")
            .frame(maxWidth: .infinity, minHeight: 64)
            .accessibilityIdentifier("MyPlateLoadingBoards")
    }

    @ViewBuilder
    private func boardChoiceResults(for selection: MyPlatePageQuery) -> some View {
        if let selected = choices.selected, !(choices.window?.items.contains { $0.id == selected.id } ?? false) {
            Text(selected.displayLabel).font(.subheadline).foregroundStyle(.secondary)
        }
        if let window = choices.window, !window.items.isEmpty || window.hasMore || window.hasEarlier {
            boardChoiceRows
        } else if choices.window?.isLoading == true || (choices.window == nil && choices.errorMessage == nil) {
            loadingBoards
        }
        if let message = choices.errorMessage ?? choices.window?.errorMessage {
            AgendaWarningView(message: message)
            Button("Try again") {
                Task {
                    await choices.load(api: store.api, query: selection, accountIdentity: accountIdentity,
                        selectedID: boardId, retainedSelection: selectedBoardChoice, force: true)
                    choices.synchronizeFailures()
                    if choices.selected == nil, choices.errorMessage != nil { selectedBoardChoice = nil }
                }
            }.disabled(choices.window?.isLoading == true)
        }
    }

    private var boardChoiceRows: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if choices.window?.hasEarlier == true {
                    ProgressView().id(-1).frame(maxWidth: .infinity, minHeight: 44)
                }
                ForEach(choices.window?.items ?? []) { board in
                    Button {
                        choices.choose(board); selectedBoardChoice = board; boardId = board.id
                    } label: {
                        HStack {
                            Text(board.displayLabel).frame(maxWidth: .infinity, alignment: .leading)
                            if board.id == boardId { Image(systemName: "checkmark") }
                        }.frame(minHeight: 44)
                    }.id(board.id).buttonStyle(.plain)
                }
                if choices.window?.hasMore == true {
                    ProgressView().id(-2).frame(maxWidth: .infinity, minHeight: 44)
                }
            }.scrollTargetLayout()
        }
        .ktContentFittingScrollHeight(maximum: 180)
        .scrollPosition(id: $scrollBoardID)
        .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
            guard let window = choices.window else { return }
            window.visibleTaskID = window.items.first(where: { ids.contains($0.id) })?.id
            window.pinnedTaskIDs = Set([scrollBoardID].compactMap { $0 }.filter { $0 > 0 })
            Task {
                if ids.contains(-1) { await window.loadPrevious() }
                else if ids.contains(-2) { await window.loadNext() }
                choices.synchronizeFailures()
                if choices.selected == nil, choices.errorMessage != nil { selectedBoardChoice = nil }
            }
        }
    }
}

private struct WorkQueuePill: View {
    var title: String
    var value: Int?
    var isLoading = false
    var tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(value.map(String.init) ?? "—")
                    .font(.headline.weight(.bold))
                    .redacted(reason: isLoading ? .placeholder : [])
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(tint.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value.map(String.init) ?? (isLoading ? "Loading" : "Unavailable"))
    }
}
