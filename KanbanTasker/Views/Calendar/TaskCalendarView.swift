import SwiftUI

struct CalendarMonthCollapseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.up")
                .ktToolbarLabelTarget()
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Collapse month calendar")
        .help("Collapse month calendar")
    }
}

struct TaskCalendarView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @State private var visibleMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date())) ?? Date()
    @State private var selectedDate = Calendar.current.startOfDay(for: Date())
    @State private var viewport = CalendarAgendaViewport()
    @State private var taskToMove: KanbanTask?
    @State private var scrollTaskID: Int?
    @AppStorage("CalendarView.IsMonthGridExpanded") private var isMonthGridExpanded = true
    @AppStorage(AgendaDetailPreference.calendar) private var detailedTasks = false

    private var activeDatedTasks: [KanbanTask] {
        store.activeTasks().filter { $0.dueAt != nil }
    }

    private var presentation: CalendarAgendaPresentation {
        if store.isSignedIn {
            let queries = agendaQueries
            return viewport.presentation(summaryQuery: queries.month, dayQuery: queries.day,
                                         date: queries.day.fromDate, accountIdentity: accountIdentity)
        }
        let tasks = activeDatedTasks
            .filter { task in task.displayDueDate().map { Calendar.current.isDate($0, inSameDayAs: selectedDate) } ?? false }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)
        return CalendarAgendaPresentation(selectedTasks: tasks, selectedTaskCount: tasks.count)
    }

    var body: some View {
        let results = presentation
        return NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ScreenHeader(title: "Calendar", subtitle: selectedDate.formatted(date: .complete, time: .omitted)) {
                        HStack(spacing: 10) {
                            KoraShortcutButton()
                            HeaderAddButton(title: "Add task", isDisabled: !store.canStartTask) {
                                startTaskForSelectedDate()
                            }
                        }
                    }

                    if store.showAgendaAcrossWorkspaces || results.errorMessage != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            AgendaScopePill(isAllWorkspaces: store.showAgendaAcrossWorkspaces)
                            if let agendaError = results.errorMessage {
                                AgendaWarningView(message: agendaError)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, KTDesign.screenPadding)
                    }

                    if isMonthGridExpanded {
                        SectionPanel(
                            title: visibleMonth.formatted(.dateTime.month(.wide).year()),
                            subtitle: monthSubtitle(results),
                            accessory: AnyView(
                                CalendarMonthCollapseButton {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                        isMonthGridExpanded = false
                                    }
                                }
                            )
                        ) {
                            monthControls
                            calendarGrid(results)
                        }
                        .padding(.horizontal, KTDesign.screenPadding)
                    } else {
                        compactDateSelector(results)
                            .padding(.horizontal, KTDesign.screenPadding)
                    }

                    selectedDaySection(results)
                }
            }
            .scrollPosition(id: $scrollTaskID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                guard let window = viewport.tasks else { return }
                let visible = Set(ids)
                window.visibleTaskID = scrollTaskID.flatMap { visible.contains($0) ? $0 : nil }
                    ?? window.items.first { visible.contains($0.id) }?.id
                updateEditorPin()
                Task { await viewport.continueAtViewport(window) }
            }
            .ktFloatingTabInset()
            .background(Color.ktGroupedBackground)
            .ktInlineNavigationTitle()
            .task(id: agendaRefreshID) {
                await loadAgendaIfNeeded()
            }
            .onChange(of: store.selectedTask?.id) { updateEditorPin() }
            .onChange(of: taskToMove?.id) { updateEditorPin() }
            .onChange(of: scrollTaskID) { updateEditorPin() }
            .onChange(of: viewport.tasks?.authorityDenied) {
                viewport.synchronizeFailure()
                if viewport.tasks == nil { taskToMove = nil }
            }
            .onChange(of: moveTargetIsAvailable) {
                if !moveTargetIsAvailable { taskToMove = nil }
            }
            .onChange(of: accountIdentity) { taskToMove = nil }
            .onChange(of: store.isSignedIn) { taskToMove = nil }
            .onChange(of: store.selectedWorkspaceId) { taskToMove = nil }
            .sheet(item: $taskToMove) { task in MoveTaskSheet(task: task) }
            #if os(macOS)
            .focusedSceneValue(\.pageTaskCommand, PageTaskCommand(
                route: .init(page: .calendar), enabled: store.canStartTask, action: startTaskForSelectedDate))
            #endif
            .onDisappear { viewport.close() }
            .refreshable {
                if !store.isSignedIn { await store.refresh() }
                await refreshAnnouncementsIfSignedIn()
                await loadAgendaIfNeeded(force: true)
            }
        }
    }

    @ViewBuilder
    private func selectedDaySection(_ results: CalendarAgendaPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let count = results.selectedTaskCount {
                selectedDayTasksSection(results.selectedTasks, count: count)
            } else {
                selectedDayStatus(results)
            }
            if results.errorMessage != nil {
                selectedDayRetryButton
            }
        }
        .padding(.horizontal, KTDesign.screenPadding)
        .padding(.bottom, KTDesign.scrollBottomPadding)
    }

    private func selectedDayStatus(_ results: CalendarAgendaPresentation) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Selected day")
                    .font(.headline)
                HStack(spacing: 6) {
                    if results.errorMessage == nil {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    }
                    Text(results.dayLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            AgendaDetailMenu(detailed: $detailedTasks)
        }
    }

    private func selectedDayTasksSection(_ tasks: [KanbanTask], count: Int) -> some View {
        TaskListSection(
            title: "Selected day",
            emptyMessage: "No tasks due on this day.",
            tasks: tasks,
            store: store,
            style: .compact,
            detailed: detailedTasks,
            showsWorkspaceContext: store.showAgendaAcrossWorkspaces,
            accessory: AnyView(AgendaDetailMenu(detailed: $detailedTasks)),
            totalCount: count,
            onMoveTask: selectedDayMoveAction,
            onMutationCompleted: { Task { await loadAgendaIfNeeded(force: true) } },
            usesScrollTargets: store.isSignedIn
        )
    }

    private var selectedDayMoveAction: ((KanbanTask) -> Void)? {
        guard store.isSignedIn else { return nil }
        return { task in presentTaskMove(task) }
    }

    private var selectedDayRetryButton: some View {
        AgendaRetryButton(retryAt: [viewport.retryAt, viewport.tasks?.retryAt].compactMap { $0 }.max(),
                          isLoading: viewport.isLoading || viewport.tasks?.isLoading == true,
                          label: "Retry selected day tasks") {
            Task { await loadAgendaIfNeeded(force: true) }
        }
    }

    private func monthSubtitle(_ results: CalendarAgendaPresentation) -> String {
        guard store.isSignedIn, results.summary == nil else { return "Due dates by day" }
        return results.errorMessage == nil ? "Loading counts…" : "Counts unavailable"
    }

    private var monthControls: some View {
        HStack {
            Button {
                visibleMonth = Calendar.current.date(byAdding: .month, value: -1, to: visibleMonth) ?? visibleMonth
            } label: {
                Image(systemName: "chevron.left")
                    .foregroundStyle(Color.accentColor)
                    .ktMinimumInteractionTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous month")
            .help("Show previous month")
            Spacer()
            Button("Today") {
                visibleMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: Date())) ?? Date()
                selectDate(Date())
            }
            .buttonStyle(.bordered)
            Spacer()
            Button {
                visibleMonth = Calendar.current.date(byAdding: .month, value: 1, to: visibleMonth) ?? visibleMonth
            } label: {
                Image(systemName: "chevron.right")
                    .foregroundStyle(Color.accentColor)
                    .ktMinimumInteractionTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next month")
            .help("Show next month")
        }
    }

    private func calendarGrid(_ results: CalendarAgendaPresentation) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
            ForEach(Calendar.current.shortWeekdaySymbols, id: \.self) { day in
                Text(day.prefix(2))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
            ForEach(monthCells, id: \.self) { date in
                CalendarDayCell(
                    date: date,
                    visibleMonth: visibleMonth,
                    isSelected: Calendar.current.isDate(date, inSameDayAs: selectedDate),
                    count: taskCount(on: date, summary: results.summary),
                    countsUnavailable: results.errorMessage != nil
                ) {
                    selectDate(date)
                }
            }
        }
    }

    private func compactDateSelector(_ results: CalendarAgendaPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(selectedDate.formatted(.dateTime.weekday(.wide).month(.wide).day().year()))
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(results.dayLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                Button {
                    moveSelectedDate(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.headline)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Previous day")

                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        visibleMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: selectedDate)) ?? selectedDate
                        isMonthGridExpanded = true
                    }
                } label: {
                    Label("Month", systemImage: "calendar")
                        .lineLimit(1)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityLabel("Show month calendar")

                Button {
                    moveSelectedDate(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.headline)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Next day")
            }
        }
        .padding(12)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.18), lineWidth: 1)
        }
    }

    private var monthCells: [Date] {
        let calendar = Calendar.current
        let startOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: visibleMonth)) ?? visibleMonth
        let weekday = calendar.component(.weekday, from: startOfMonth) - 1
        let start = calendar.date(byAdding: .day, value: -weekday, to: startOfMonth) ?? startOfMonth
        return (0..<42).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private func taskCount(on date: Date, summary: CalendarDaysSummary?) -> Int? {
        if store.isSignedIn { return summary?.count(on: CalendarPageQuery.dayKey(date)) }
        return activeDatedTasks.filter { task in task.displayDueDate().map { Calendar.current.isDate($0, inSameDayAs: date) } ?? false }.count
    }

    private func moveSelectedDate(by days: Int) {
        let next = Calendar.current.date(byAdding: .day, value: days, to: selectedDate) ?? selectedDate
        selectDate(next)
    }

    private func selectDate(_ date: Date) {
        selectedDate = Calendar.current.startOfDay(for: date)
        if !Calendar.current.isDate(date, equalTo: visibleMonth, toGranularity: .month) {
            visibleMonth = Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: date)) ?? date
        }
    }

    private func startTaskForSelectedDate() {
        let due = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: selectedDate) ?? selectedDate
        store.startTask(dueAt: due)
    }

    private var agendaRefreshID: String {
        "\(accountIdentity)-\(store.isSignedIn)-\(store.showAgendaAcrossWorkspaces)-\(store.selectedWorkspaceId)-\(visibleMonth.timeIntervalSince1970)-\(selectedDate.timeIntervalSince1970)-\(TimeZone.current.identifier)-\(store.taskDataRevision)"
    }

    private var accountIdentity: String {
        "\(store.configuration.apiBaseURL.absoluteString):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration)"
    }

    private func loadAgendaIfNeeded(force: Bool = false) async {
        guard store.isSignedIn else {
            viewport.close()
            return
        }

        if force || viewport.summary == nil {
            store.refreshAgendaChecklistPreviews()
        }

        let queries = agendaQueries
        await viewport.refresh(api: store.api, summaryQuery: queries.month, dayQuery: queries.day,
            date: queries.day.fromDate, revision: store.taskDataRevision, accountIdentity: accountIdentity, force: force,
            isDeleted: { store.taskWasDeleted($0, workspaceID: $1) })
        updateEditorPin()
    }

    private var agendaQueries: (month: CalendarPageQuery, day: CalendarPageQuery) {
        let calendar = Calendar.current
        let cells = monthCells
        let from = cells.first ?? visibleMonth
        let to = calendar.date(byAdding: .day, value: 1, to: cells.last ?? visibleMonth) ?? from
        let nextDay = calendar.date(byAdding: .day, value: 1, to: selectedDate) ?? selectedDate
        let scope: AgendaScope = store.showAgendaAcrossWorkspaces ? .all : .current
        let monthQuery = CalendarPageQuery(scope: scope, workspaceID: store.selectedWorkspaceId,
            fromDate: CalendarPageQuery.dayKey(from), toDate: CalendarPageQuery.dayKey(to), timeZoneID: TimeZone.current.identifier)
        let dayQuery = CalendarPageQuery(scope: scope, workspaceID: store.selectedWorkspaceId,
            fromDate: CalendarPageQuery.dayKey(selectedDate), toDate: CalendarPageQuery.dayKey(nextDay), timeZoneID: TimeZone.current.identifier)
        return (monthQuery, dayQuery)
    }

    private func updateEditorPin() {
        guard let window = viewport.tasks else { return }
        var pins = Set(store.selectedTask.map { [$0.id] } ?? [])
        if let taskToMove { pins.insert(taskToMove.id) }
        if let scrollTaskID, window.items.contains(where: { $0.id == scrollTaskID }) { pins.insert(scrollTaskID) }
        window.pinnedTaskIDs = pins
    }

    private var moveTargetIsAvailable: Bool {
        guard let task = taskToMove else { return true }
        return viewport.tasks?.items.contains { $0.id == task.id && $0.workspaceId == task.workspaceId } == true
    }

    private func presentTaskMove(_ task: KanbanTask) {
        guard store.isSignedIn,
              (task.workspaceId ?? store.selectedWorkspaceId) == store.selectedWorkspaceId else { return }
        taskToMove = task
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }
}

struct CalendarDayCell: View {
    var date: Date
    var visibleMonth: Date
    var isSelected: Bool
    var count: Int?
    var countsUnavailable = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Text(date.formatted(.dateTime.day()))
                    .font(.subheadline.weight(isSelected ? .bold : .regular))
                // Reserve the badge line at every Dynamic Type size.
                Text((count ?? 0).formatted())
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue.opacity(0.18), in: Capsule())
                    .opacity((count ?? 0) > 0 ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .foregroundStyle(Calendar.current.isDate(date, equalTo: visibleMonth, toGranularity: .month) ? .primary : .tertiary)
            .background(isSelected ? Color.accentColor.opacity(0.16) : Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(date.formatted(date: .complete, time: .omitted))
        .accessibilityValue(count.map { CountLabelText.tasks($0) } ?? (countsUnavailable ? "Count unavailable" : "Loading"))
        .accessibilityHint(Calendar.current.isDateInToday(date) ? "Today" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
