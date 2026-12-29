import SwiftUI

struct SchedulerView: View {
    var usesExistingNavigation = false
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(\.calendar) private var displayCalendar
    @Environment(\.timeZone) private var displayTimeZone
    @State private var mode = SchedulerMode.week
    @AppStorage("scheduler.displayStyle") private var displayStyle = SchedulerDisplayStyle.timeGrid
    @State private var selectedDate = Date()
    @State private var agenda: CalendarAgenda?
    @State private var agendaError: String?
    @State private var viewport = SchedulerAgendaViewport()
    @State private var scrollOccurrenceID: Int?
    @State private var openingOccurrenceID: Int?
    @State private var openingProjectionID: UUID?
    @State private var openingReadID: UUID?

    private var usesHostedSchedule: Bool { store.isSignedIn && store.configuration.authMode != .localDevelopment }
    private var calendar: Calendar {
        var value = displayCalendar
        value.timeZone = displayTimeZone
        return value
    }
    private var scheduleQuery: SchedulerPageQuery? {
        try? SchedulerPageQuery(scope: store.showAgendaAcrossWorkspaces ? .all : .current,
                                workspaceID: store.selectedWorkspaceId, selectedDate: selectedDate, mode: mode,
                                calendar: calendar)
    }
    private var accountIdentity: String {
        "\(store.configuration.apiBaseURL.absoluteString):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration):\(store.accountSessionGeneration)"
    }
    private var displayedError: String? { usesHostedSchedule ? viewport.errorMessage ?? agendaError : agendaError }

    private var appointments: [TaskAppointment] {
        let source: [KanbanTask]
        if store.showAgendaAcrossWorkspaces {
            source = agenda?.tasks ?? []
        } else {
            source = store.tasks
        }
        return SchedulerBuilder.appointments(tasks: source, boards: store.boards, columnsByBoard: store.columnsByBoard)
    }

    private var isWaitingForAgenda: Bool {
        store.showAgendaAcrossWorkspaces && agenda == nil && agendaError == nil
    }

    private var visibleAppointments: [TaskAppointment] {
        return appointments.filter { appointment in
            switch mode {
            case .day:
                return calendar.isDate(appointment.start, inSameDayAs: selectedDate)
            case .week:
                return calendar.isDate(appointment.start, equalTo: selectedDate, toGranularity: .weekOfYear)
            case .month:
                return calendar.isDate(appointment.start, equalTo: selectedDate, toGranularity: .month)
            }
        }
    }

    private var visibleMonthGroups: [SchedulerDayGroup] {
        SchedulerAppointmentGrouping.monthGroups(appointments: appointments, selectedDate: selectedDate, calendar: calendar)
    }

    private var controlsSubtitle: String {
        switch mode {
        case .month:
            SchedulerEntryPresentation.dateLabel(selectedDate, style: .dateTime.month(.wide).year(), calendar: calendar)
        default:
            SchedulerEntryPresentation.dateLabel(selectedDate, style: .init(date: .abbreviated, time: .omitted), calendar: calendar)
        }
    }

    var body: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
          GeometryReader { geometry in
            Group {
                if displayStyle == .agenda { agendaContent(wide: geometry.size.width >= 700) }
                else { gridContent(wide: geometry.size.width >= 700) }
            }
            .environment(\.calendar, calendar)
            .background(Color.ktGroupedBackground)
            .navigationTitle(displayStyle == .timeGrid ? "Scheduler" : "")
            .ktInlineNavigationTitle()
            #if os(macOS)
            .focusedSceneValue(\.pageTaskCommand, PageTaskCommand(
                route: .init(page: .scheduler), enabled: canStartDraft, action: startTaskForSelectedDate))
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) { viewOptions }
            }
            // Layout is presentation state, not ownership of the initial read.
            // Switching layouts must not cancel a same-query refresh in flight.
            .task(id: agendaRefreshID) { await loadAgendaIfNeeded() }
            .task(id: displayStyle) { await fillGridIfNeeded() }
            .onDisappear { viewport.close(); openingReadID = nil; openingOccurrenceID = nil; openingProjectionID = nil }
            .onChange(of: agendaRefreshID) { _, _ in openingReadID = nil; openingOccurrenceID = nil; openingProjectionID = nil }
          }
        }
    }

    private func agendaContent(wide: Bool) -> some View {
        ScrollView {
                VStack(spacing: 16) {
                    ScreenHeader(title: "Scheduler", subtitle: "Time-based planning across your boards.") {
                        KoraShortcutButton()
                    }

                    if store.showAgendaAcrossWorkspaces || displayedError != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            AgendaScopePill(isAllWorkspaces: store.showAgendaAcrossWorkspaces)
                            if let agendaError = displayedError {
                                AgendaWarningView(message: agendaError)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, KTDesign.screenPadding)
                    }

                    SectionPanel(title: mode.rawValue, subtitle: controlsSubtitle) {
                        if wide {
                            dateRangePicker
                        }
                        DatePicker("Date", selection: $selectedDate, displayedComponents: .date)
                            .datePickerStyle(.compact)
                    }
                    .padding(.horizontal, KTDesign.screenPadding)

                    LazyVStack(spacing: 10) {
                        if usesHostedSchedule {
                            hostedSchedule
                        } else if isWaitingForAgenda {
                            SchedulerLoadingView()
                                .frame(minHeight: 320)
                        } else if mode == .month {
                            if visibleMonthGroups.isEmpty {
                                EmptyStateView(icon: "calendar.badge.clock", title: "No scheduled tasks", message: "Tasks with due or start dates will appear here.")
                                    .frame(minHeight: 320)
                            } else {
                                ForEach(visibleMonthGroups) { group in
                                    SchedulerDaySection(group: group)
                                }
                            }
                        } else if visibleAppointments.isEmpty {
                            EmptyStateView(icon: "calendar.badge.clock", title: "No scheduled tasks", message: "Tasks with due or start dates will appear here.")
                                .frame(minHeight: 320)
                        } else {
                            ForEach(visibleAppointments) { appointment in
                                AppointmentRow(appointment: appointment, showsDateContext: mode == .week)
                            }
                        }
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, KTDesign.scrollBottomPadding)
                }
            }
            .ktFloatingTabInset()
            .scrollPosition(id: $scrollOccurrenceID, anchor: .top)
            .onScrollTargetVisibilityChange(idType: Int.self) { updateVisibleOccurrences($0) }
            .refreshable { await refreshSchedule() }
    }

    private var dateRangePicker: some View {
        Picker("Date range", selection: $mode) {
            ForEach(SchedulerMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var canStartDraft: Bool {
        store.canStartTask && openingOccurrenceID == nil && !store.isTaskEditorPresented
    }

    private func startTaskForSelectedDate() {
        guard canStartDraft,
              let start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: selectedDate),
              calendar.isDate(start, inSameDayAs: selectedDate) else { return }
        store.startTask(startAt: start)
    }

    private var viewOptions: some View {
        SchedulerRetryControls(retryAt: viewport.retryAt) { coolingDown in
            Menu {
                Picker("Layout", selection: $displayStyle) {
                    ForEach(SchedulerDisplayStyle.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Date range", selection: $mode) {
                    ForEach(SchedulerMode.allCases) { Text($0.rawValue).tag($0) }
                }
                if let scheduledEntryCount {
                    Section("Selected date range") {
                        Text(SchedulerEntryPresentation.countLabel(scheduledEntryCount))
                    }
                }
                Divider()
                Button("New task on selected date", systemImage: "plus", action: startTaskForSelectedDate)
                    .disabled(!canStartDraft)
                Button("Refresh schedule", systemImage: "arrow.clockwise") {
                    Task { await refreshSchedule() }
                }.disabled(store.isLoading || viewport.isLoading || viewport.isFillingGrid || coolingDown)
            } label: {
                #if os(macOS)
                Label("View", systemImage: "slider.horizontal.3")
                #else
                Image(systemName: "slider.horizontal.3")
                    .frame(minWidth: 44, minHeight: 44)
                #endif
            }
            .accessibilityLabel("Schedule view options")
            .accessibilityValue("\(displayStyle.rawValue), \(mode.rawValue)")
            .help("Choose Agenda or Time Grid and Day, Week or Month")
        }
    }

    private var gridEntries: [SchedulerGridEntry] {
        if usesHostedSchedule {
            guard hasCurrentGridWindow else { return [] }
            return (visibleSnapshot?.items ?? []).map(SchedulerGridEntry.init)
        }
        return appointments.map(SchedulerGridEntry.init)
    }

    private var hasCurrentGridWindow: Bool {
        guard let scheduleQuery else { return false }
        return viewport.window != nil && viewport.owns(query: scheduleQuery, accountIdentity: accountIdentity)
    }

    private var gridIsComplete: Bool {
        !usesHostedSchedule || (viewport.window != nil && viewport.window?.hasMore == false && viewport.window?.hasEarlier == false)
    }

    private var scheduledEntryCount: Int? {
        visibleSnapshot?.totalCount
    }

    private var visibleSnapshot: SchedulerVisibleSnapshot? {
        guard usesHostedSchedule, hasCurrentGridWindow, let window = viewport.window else { return nil }
        return SchedulerVisibleSnapshot(items: window.items, totalCount: window.totalCount,
                                        knownDeletedOccurrenceIDs: viewport.deletedOccurrenceIDs) {
            store.taskWasDeleted($0, workspaceID: $1)
        }
    }

    private func gridContent(wide: Bool) -> some View {
        let renderedAccount = accountIdentity
        let renderedProjection = viewport.projectionID
        return VStack(spacing: 8) {
            VStack(spacing: 8) {
                if wide {
                    dateRangePicker
                }
                ViewThatFits(in: .horizontal) {
                    if wide {
                        HStack {
                            dateNavigation
                            Spacer(minLength: 8)
                            scheduleStatus(compact: false).fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 8)
                            dateSelection
                        }
                    }
                    HStack {
                        dateNavigation
                        Spacer(minLength: 8)
                        scheduleStatus(compact: true)
                        dateSelection
                    }
                    VStack(spacing: 4) {
                        dateSelection
                        HStack { dateNavigation; scheduleStatus(compact: true) }
                    }
                }
                if store.showAgendaAcrossWorkspaces { AgendaScopePill(isAllWorkspaces: true) }
                if let displayedError { AgendaWarningView(message: displayedError) }
                if usesHostedSchedule { gridLoadingStatus }
            }
            .padding(.horizontal, KTDesign.screenPadding)
            if (usesHostedSchedule && !hasCurrentGridWindow) || (!usesHostedSchedule && isWaitingForAgenda) {
                VStack(spacing: 12) {
                    if displayedError == nil { ProgressView(); Text("Loading schedule…").foregroundStyle(.secondary) }
                    else { Text("Schedule unavailable").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SchedulerTimeGrid(entries: gridEntries, mode: mode, selectedDate: selectedDate,
                    dayCounts: usesHostedSchedule ? viewport.days.map { Dictionary($0.days.map { ($0.date, $0.totalCount) }, uniquingKeysWith: { first, _ in first }) } : nil,
                    dayCountsAreStale: visibleSnapshot?.dayCountsAreStale ?? false,
                    isComplete: gridIsComplete, openingID: openingOccurrenceID,
                    presentationScope: "\(renderedAccount)-\(renderedProjection?.uuidString ?? agendaRefreshID)",
                    createDraft: { date in
                        guard renderedAccount == accountIdentity, renderedProjection == viewport.projectionID,
                              !usesHostedSchedule || hasCurrentGridWindow, gridIsComplete,
                              displayedError == nil, !viewport.isLoading, openingOccurrenceID == nil,
                              store.canStartTask, !store.isTaskEditorPresented else { return }
                        store.startTask(startAt: date)
                    },
                    selectDay: { selectedDate = $0; mode = .day }, open: {
                        openGridEntry($0, account: renderedAccount, projectionID: renderedProjection)
                    })
                    .environment(\.calendar, calendar)
                    .id("\(scheduleQuery?.identity ?? selectedDate.description)-\(accountIdentity)")
                    .disabled(viewport.isLoading)
            }
        }
        .padding(.top, 8)
        // This is a viewport, not an agenda/list with trailing scroll content.
        // Native navigation/tab safe areas already bound the available space;
        // adding the list's 92-point inset here leaves an empty band below the grid.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var dateSelection: some View {
        DatePicker("Date", selection: $selectedDate, displayedComponents: .date).labelsHidden().datePickerStyle(.compact)
    }

    private var dateNavigation: some View {
        HStack(spacing: 8) {
            Button { moveDate(-1) } label: { Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Previous \(mode.rawValue.lowercased())")
            Button("Today") { selectedDate = Date() }.frame(minWidth: 44, minHeight: 44)
            Button { moveDate(1) } label: { Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Next \(mode.rawValue.lowercased())")
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func scheduleStatus(compact: Bool) -> some View {
        HStack {
            if openingOccurrenceID != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Opening task")
                if !compact { Text("Opening task…") }
            } else if viewport.isLoading || viewport.isFillingGrid {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(viewport.isPreparing ? "Preparing schedule" : "Loading schedule")
                if !compact { Text(viewport.isPreparing ? "Preparing schedule…" : "Loading schedule…") }
            } else if !compact, let scheduledEntryCount {
                Text(SchedulerEntryPresentation.countLabel(scheduledEntryCount))
            }
        }.font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var gridLoadingStatus: some View {
        if hasCurrentGridWindow, let window = viewport.window, !gridIsComplete, mode != .month, !viewport.isFillingGrid {
            VStack(spacing: 2) {
                Text("Showing \(visibleSnapshot?.items.count ?? 0) of \(scheduledEntryCount ?? 0) entries. Some times may have more tasks.")
                    .font(.caption).foregroundStyle(.secondary)
                SchedulerRetryControls(retryAt: viewport.retryAt) { coolingDown in
                    HStack {
                        if window.hasEarlier { Button("Previous entries") { Task { await pageGrid(previous: true) } }.frame(minHeight: 44) }
                        if window.hasMore { Button("More entries") { Task { await pageGrid(previous: false) } }.frame(minHeight: 44) }
                    }.disabled(window.isLoading || coolingDown)
                }
            }
        }
    }

    private func moveDate(_ value: Int) {
        if let date = calendar.date(byAdding: mode.component, value: value, to: selectedDate) { selectedDate = date }
    }

    private func pageGrid(previous: Bool) async {
        viewport.window?.visibleTaskID = nil; viewport.window?.pinnedTaskIDs = []
        await continueHostedSchedule(previous: previous)
    }

    private func openGridEntry(_ id: Int, account: String, projectionID: UUID?) {
        guard account == accountIdentity else { return }
        if usesHostedSchedule, projectionID == viewport.projectionID,
           let occurrence = viewport.window?.items.first(where: { $0.id == id }) {
            Task { await openHostedOccurrence(occurrence, projectionID: projectionID) }
        } else if !usesHostedSchedule, let appointment = appointments.first(where: { $0.id == id }) {
            Task { await store.openTask(appointment.task) }
        }
    }

    private var agendaRefreshID: String {
        if !usesHostedSchedule { return "\(store.showAgendaAcrossWorkspaces)-\(store.selectedWorkspaceId)-\(store.taskDataRevision)" }
        return "\(accountIdentity)-\(usesHostedSchedule)-\(store.showAgendaAcrossWorkspaces)-\(store.selectedWorkspaceId)-\(scheduleQuery?.identity ?? "unavailable")-\(store.taskDataRevision)"
    }

    private func loadAgendaIfNeeded(force: Bool = false) async {
        if usesHostedSchedule {
            agenda = nil; agendaError = nil
            guard let scheduleQuery else { viewport.close(); return }
            let identity = accountIdentity
            await viewport.refresh(api: store.api, query: scheduleQuery, accountIdentity: identity,
                                   revision: store.taskDataRevision, force: force,
                                   isDeleted: { [weak store] in store?.taskWasDeleted($0, workspaceID: $1) ?? false })
            guard !Task.isCancelled, identity == accountIdentity,
                  scheduleQuery.identity == self.scheduleQuery?.identity else { return }
            await fillGridIfNeeded()
            if viewport.didResetProjection { scrollOccurrenceID = nil }
            return
        }
        viewport.close()
        guard store.showAgendaAcrossWorkspaces else {
            agenda = nil
            agendaError = nil
            return
        }
        do {
            agenda = try await store.api.getCalendarAgenda(AgendaQuery(
                scope: .all,
                workspaceId: store.selectedWorkspaceId,
                date: nil,
                from: calendar.date(byAdding: .year, value: -1, to: Date()),
                to: calendar.date(byAdding: .year, value: 1, to: Date()),
                query: nil,
                priority: nil,
                includeArchived: false
            ))
            agendaError = nil
        } catch {
            if error is CancellationError {
                return
            }
            if let urlError = error as? URLError, urlError.code == .cancelled {
                return
            }
            agendaError = APIError.userFacingMessage(for: error)
        }
    }

    private func fillGridIfNeeded() async {
        guard !Task.isCancelled, displayStyle == .timeGrid, mode != .month,
              usesHostedSchedule, let scheduleQuery, hasCurrentGridWindow,
              !viewport.isLoading else { return }
        viewport.window?.visibleTaskID = nil; viewport.window?.pinnedTaskIDs = []
        await viewport.fillGrid(api: store.api, query: scheduleQuery,
                                accountIdentity: accountIdentity, revision: store.taskDataRevision)
    }

    private func refreshSchedule() async {
        if !usesHostedSchedule { await store.refresh() }
        await announcements.refresh(isSignedIn: store.isSignedIn)
        await loadAgendaIfNeeded(force: true)
    }

    @ViewBuilder
    private var hostedSchedule: some View {
        if viewport.isPreparing {
            HStack { ProgressView(); Text("Preparing schedule…") }
        } else if viewport.isLoading && viewport.window == nil {
            SchedulerLoadingView().frame(minHeight: 320)
        }
        if let window = viewport.window, let snapshot = visibleSnapshot {
            let remaining = snapshot.items
            Text(SchedulerEntryPresentation.countLabel(snapshot.totalCount))
                .font(.caption).foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            if remaining.isEmpty && !viewport.isLoading {
                EmptyStateView(icon: "calendar.badge.clock", title: "No scheduled tasks", message: "Tasks with due or start dates will appear here.")
                    .frame(minHeight: 320)
            }
            if window.hasEarlier {
                Button("Previous entries") { Task { await continueHostedSchedule(previous: true) } }
                    .frame(minHeight: 44).disabled(window.isLoading || viewport.isLoading)
            }
            ForEach(remaining) { occurrence in
                let renderedProjection = viewport.projectionID
                VStack(alignment: .leading, spacing: 8) {
                    if mode == .month, isFirstRetainedOccurrenceOnDay(occurrence, items: remaining) {
                        Text(hostedDayTitle(occurrence))
                            .font(.headline)
                    }
                    HostedScheduleRow(occurrence: occurrence, showsDateContext: mode == .week,
                                      isOpening: openingProjectionID == renderedProjection && openingOccurrenceID == occurrence.id) {
                        Task { await openHostedOccurrence(occurrence, projectionID: renderedProjection) }
                    }
                    .disabled(viewport.isLoading)
                }
                .id(occurrence.id)
            }
            .scrollTargetLayout()
            if window.hasMore {
                Button("More entries") { Task { await continueHostedSchedule(previous: false) } }
                    .frame(minHeight: 44).disabled(window.isLoading || viewport.isLoading)
            }
            if window.isLoading { ProgressView() }
        }
        if displayedError != nil {
            SchedulerRetryControls(retryAt: viewport.retryAt) { coolingDown in
                Button("Refresh schedule") { Task { await loadAgendaIfNeeded(force: true) } }
                    .frame(minHeight: 44).disabled(viewport.isLoading || coolingDown)
            }
        }
        if viewport.didResetProjection {
            Text("Schedule changed. Showing the beginning of this date range.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func isFirstRetainedOccurrenceOnDay(_ occurrence: SchedulerOccurrence, items: [SchedulerOccurrence]) -> Bool {
        let date = CalendarPageQuery.dayKey(presentationDay(occurrence), timeZone: displayTimeZone)
        return items.first(where: { CalendarPageQuery.dayKey(presentationDay($0), timeZone: displayTimeZone) == date })?.id == occurrence.id
    }

    private func presentationDay(_ occurrence: SchedulerOccurrence) -> Date {
        max(occurrence.startsAt, scheduleQuery?.from ?? occurrence.startsAt)
    }

    private func hostedDayTitle(_ occurrence: SchedulerOccurrence) -> String {
        let date = presentationDay(occurrence)
        let title = SchedulerEntryPresentation.dateLabel(date, style: .dateTime.weekday(.wide).month(.wide).day(), calendar: calendar)
        if visibleSnapshot?.dayCountsAreStale == true { return "\(title) · Count needs refresh" }
        let count = viewport.days?.count(on: CalendarPageQuery.dayKey(date, timeZone: displayTimeZone)) ?? 0
        return "\(title) · \(count)"
    }

    private func updateVisibleOccurrences(_ ids: [Int]) {
        guard displayStyle == .agenda, usesHostedSchedule, let window = viewport.window else { return }
        let visible = Set(ids)
        window.visibleTaskID = scrollOccurrenceID.flatMap { visible.contains($0) ? $0 : nil }
            ?? window.items.first(where: { visible.contains($0.id) })?.id
        window.pinnedTaskIDs = visible
        let rows = window.items.filter { visible.contains($0.id) }
        guard let first = rows.first, let last = rows.last else { return }
        if window.hasEarlier, window.items.prefix(10).contains(where: { $0.id == first.id }) {
            Task { await continueHostedSchedule(previous: true) }
        } else if window.hasMore, window.items.suffix(15).contains(where: { $0.id == last.id }) {
            Task { await continueHostedSchedule(previous: false) }
        }
    }

    private func continueHostedSchedule(previous: Bool) async {
        guard usesHostedSchedule, let scheduleQuery else { return }
        await viewport.continueWindow(previous: previous, api: store.api, query: scheduleQuery,
                                      accountIdentity: accountIdentity, revision: store.taskDataRevision)
        if viewport.didResetProjection { scrollOccurrenceID = nil }
    }

    private func openHostedOccurrence(_ occurrence: SchedulerOccurrence, projectionID: UUID?) async {
        guard usesHostedSchedule, let projectionID, viewport.canOpen(occurrence, projectionID: projectionID),
              openingOccurrenceID == nil || openingProjectionID != projectionID else { return }
        let owner = accountIdentity, queryOwner = agendaRefreshID, projection = viewport.projectionID
        let openOwner = store.taskEditorOperationIdentity, accountGeneration = store.accountSessionGeneration
        let operationAPI = store.api, readID = UUID()
        openingReadID = readID
        openingOccurrenceID = occurrence.id
        openingProjectionID = projectionID
        defer { if openingReadID == readID { openingReadID = nil; openingOccurrenceID = nil; openingProjectionID = nil } }
        do {
            let task = try await operationAPI.getScheduleTask(occurrence.taskId, workspaceID: occurrence.workspaceId)
            try Task.checkCancellation()
            guard openingReadID == readID, accountIdentity == owner, agendaRefreshID == queryOwner, viewport.projectionID == projection,
                  store.taskEditorOperationIdentity == openOwner,
                  viewport.canOpen(occurrence, projectionID: projectionID) else { return }
            guard task.id == occurrence.taskId, task.workspaceId == occurrence.workspaceId else {
                throw APIError.requestFailed(502, "This scheduled task could not be opened.")
            }
            await store.openVerifiedAgendaTask(task, workspaceId: occurrence.workspaceId,
                                                expectedAccountGeneration: accountGeneration, expectedOpenID: openOwner)
        } catch is CancellationError {
        } catch {
            guard accountIdentity == owner, agendaRefreshID == queryOwner else { return }
            agendaError = APIError.userFacingMessage(for: error)
        }
    }
}

/// Only the retry controls update at the cooldown deadline. No periodic page
/// redraw, automatic API retry, or change to the viewport's admission rules.
struct SchedulerRetryControls<Content: View>: View {
    let retryAt: Date?
    @ViewBuilder var content: (Bool) -> Content
    @State private var elapsedDeadline: Date?

    var body: some View {
        content(retryAt.map { $0 > Date() && $0 != elapsedDeadline } ?? false)
            .task(id: retryAt) {
                guard let retryAt else { return }
                let remaining = retryAt.timeIntervalSinceNow
                guard remaining > 0 else { return }
                do {
                    try await Task.sleep(for: .seconds(remaining))
                    try Task.checkCancellation()
                    elapsedDeadline = retryAt
                } catch is CancellationError {
                    // Replaced deadline or dismissed controls; no stale update.
                } catch {}
            }
    }
}

private struct SchedulerDaySection: View {
    @Environment(\.calendar) private var calendar
    var group: SchedulerDayGroup

    private var isPastDay: Bool {
        group.date < calendar.startOfDay(for: Date())
    }

    private var title: String {
        if calendar.isDateInToday(group.date) {
            return "Today, \(SchedulerEntryPresentation.dateLabel(group.date, style: .dateTime.month(.wide).day(), calendar: calendar))"
        }
        return SchedulerEntryPresentation.dateLabel(group.date, style: .dateTime.weekday(.wide).month(.wide).day(), calendar: calendar)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                if isPastDay {
                    Text("Overdue")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
                Spacer()
                Text("\(group.appointments.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.thinMaterial, in: Capsule())
            }
            ForEach(group.appointments) { appointment in
                AppointmentRow(appointment: appointment, showsDateContext: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }
}

private struct AppointmentRow: View {
    @Environment(\.calendar) private var calendar
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 58
    var appointment: TaskAppointment
    var showsDateContext = false

    var body: some View {
        Button {
            Task { await store.openTask(appointment.task) }
        } label: {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                    Text(SchedulerEntryPresentation.dateLabel(appointment.start, style: .dateTime.hour().minute(), calendar: calendar))
                        .font(.caption.bold())
                    Text(SchedulerEntryPresentation.dateLabel(appointment.end, style: .dateTime.hour().minute(), calendar: calendar))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : timeWidth, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(appointment.task.effectivePriority.color)
                        .frame(width: 5)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(appointment.task.title.isEmpty ? "Untitled task" : appointment.task.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    if showsDateContext {
                        Text(SchedulerEntryPresentation.dateLabel(appointment.start, style: .dateTime.weekday(.abbreviated).month(.abbreviated).day(), calendar: calendar))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(calendar.isDateInToday(appointment.start) ? .blue : .secondary)
                    }
                    Text(appointment.contextText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                PriorityBadge(priority: appointment.task.effectivePriority)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                    .stroke(.separator.opacity(0.25), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct SchedulerLoadingView: View {
    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading schedule...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct HostedScheduleRow: View {
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 58
    let occurrence: SchedulerOccurrence
    let showsDateContext: Bool
    let isOpening: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                    Text(occurrence.isAllDay ? "All day" : SchedulerEntryPresentation.dateLabel(occurrence.startsAt, style: .dateTime.hour().minute(), calendar: calendar)).font(.caption.bold())
                    if !occurrence.isAllDay { Text(SchedulerEntryPresentation.dateLabel(occurrence.endsAt, style: .dateTime.hour().minute(), calendar: calendar)).font(.caption2).foregroundStyle(.secondary) }
                }
                .monospacedDigit()
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : timeWidth, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize {
                    RoundedRectangle(cornerRadius: 3).fill(occurrence.effectivePriority.color).frame(width: 5)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(occurrence.title.isEmpty ? "Untitled task" : occurrence.title).font(.headline).foregroundStyle(.primary)
                    if showsDateContext {
                        Text(SchedulerEntryPresentation.dateLabel(occurrence.startsAt, style: .dateTime.weekday(.abbreviated).month(.abbreviated).day(), calendar: calendar)).font(.caption)
                    }
                    Text(occurrence.contextText).font(.caption).foregroundStyle(.secondary)
                    Text(SchedulerEntryPresentation.kindLabel(occurrence.kind, isRecurring: occurrence.isRecurring))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                PriorityBadge(priority: occurrence.effectivePriority)
                    .opacity(isOpening ? 0 : 1)
                    .overlay { if isOpening { ProgressView() } }
                    .accessibilityHidden(isOpening)
            }
            .padding(14).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous).stroke(.separator.opacity(0.25), lineWidth: 1) }
        }
        .buttonStyle(.plain).disabled(isOpening)
        .accessibilityLabel("\(occurrence.title.isEmpty ? "Untitled task" : occurrence.title), \(SchedulerEntryPresentation.kindLabel(occurrence.kind, isRecurring: occurrence.isRecurring)), \(occurrence.isAllDay ? "All day" : SchedulerEntryPresentation.dateLabel(occurrence.startsAt, style: .dateTime, calendar: calendar)), \(occurrence.contextText)")
        .accessibilityValue(isOpening ? "Opening task" : occurrence.effectivePriority.rawValue)
    }
}
