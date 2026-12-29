import SwiftUI

enum WatchAgendaPresentationPolicy {
    static func showsDedicatedInitialSynchronization(
        hasStarted: Bool,
        hasSnapshot: Bool,
        isReachable: Bool,
        isInitialSynchronizing: Bool
    ) -> Bool {
        !hasStarted || isInitialSynchronizing || (!hasSnapshot && isReachable)
    }
}

struct WatchAgendaRootView: View {
    let store: WatchAgendaStore
    @Environment(\.redactionReasons) private var redactionReasons

    var body: some View {
        @Bindable var store = store
        Group {
            if redactionReasons.contains(.privacy) {
                // watchOS uses a privacy-redacted snapshot as the app's launch image.
                // Replace the agenda hierarchy instead of exposing task-shaped
                // placeholders behind the system launch activity indicator.
                Color.black
                    .ignoresSafeArea()
            } else if WatchAgendaPresentationPolicy.showsDedicatedInitialSynchronization(
                hasStarted: store.hasStarted,
                hasSnapshot: store.snapshot != nil,
                isReachable: store.isReachable,
                isInitialSynchronizing: store.isInitialSynchronizing
            ) {
                WatchInitialSynchronizationView(store: store)
            } else {
                NavigationStack(path: $store.navigationPath) {
                    WatchAgendaView(store: store)
                        .navigationDestination(for: Int.self) { taskID in
                            if let task = store.task(withID: taskID), let envelope = store.envelope {
                                WatchTaskDetailView(
                                    task: task,
                                    store: store,
                                    phoneInstallationID: envelope.phoneInstallationID,
                                    snapshotRevision: envelope.revision
                                )
                            } else {
                                WatchMissingTaskView()
                            }
                        }
                }
            }
        }
    }
}

private struct WatchAgendaView: View {
    let store: WatchAgendaStore

    var body: some View {
        Group {
            if let snapshot = store.snapshot {
                switch snapshot.state {
                case .ready:
                    agendaList(snapshot)
                case .empty:
                    stateList(
                        icon: "checkmark.circle",
                        title: "Nothing scheduled",
                        message: snapshot.message ?? "Your agenda is clear."
                    )
                case .checking:
                    checkingView
                case .signedOut:
                    stateList(
                        icon: "iphone.and.arrow.forward",
                        title: "Sign in on iPhone",
                        message: "Open Kanban Tasker on your iPhone to sign in."
                    )
                case .locked:
                    stateList(
                        icon: "lock.fill",
                        title: "Workspace locked",
                        message: snapshot.message ?? "Review workspace access on your iPhone."
                    )
                case .unavailable:
                    stateList(
                        icon: "exclamationmark.triangle.fill",
                        title: "Temporarily unavailable",
                        message: snapshot.message ?? "Open Kanban Tasker on your iPhone and try again."
                    )
                }
            } else {
                stateList(
                    icon: "iphone.slash",
                    title: "iPhone needed",
                    message: "Open Kanban Tasker on your paired iPhone to sync your agenda."
                )
            }
        }
        .navigationTitle("Agenda")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.isRefreshing || !store.isReachable)
                .accessibilityLabel(store.isManuallyRefreshing ? "Refreshing agenda" : "Refresh agenda")
            }
        }
    }

    private func agendaList(_ snapshot: WidgetAgendaSnapshot) -> some View {
        let grouped = WatchAgendaTaskGrouping.grouped(snapshot.tasks, preservingOrder: snapshot.isServerOrdered == true)
        return List {
            statusHeader(snapshot)

            ForEach(WatchAgendaTaskSection.allCases, id: \.self) { section in
                if let tasks = grouped[section], !tasks.isEmpty {
                    Section(section.title) {
                        ForEach(tasks) { task in
                            NavigationLink(value: task.id) {
                                WatchTaskRow(task: task, showsWorkspace: snapshot.scopeLabel == "All workspaces")
                            }
                            .privacySensitive()
                        }
                    }
                }
            }

            if store.hiddenTaskCount > 0 {
                Section {
                    Label("\(store.hiddenTaskCount) more on iPhone", systemImage: "iphone")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            SoftwareNoticesButton()
        }
    }

    @ViewBuilder
    private func statusHeader(_ snapshot: WidgetAgendaSnapshot) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.scopeLabel)
                    .font(.headline)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Image(systemName: store.isReachable ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                    if store.isManuallyRefreshing {
                        Text("Refreshing…")
                    } else if store.isAutomaticallyRefreshing {
                        Text("Updating…")
                    } else {
                        Text(WatchAgendaRefreshPolicy.updateLabel(
                            isReachable: store.isReachable,
                            hasSynchronizationIssue: store.synchronizationMessage != nil
                        ))
                        Text(snapshot.generatedAt, style: .relative)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                if let message = store.synchronizationMessage {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private func stateList(icon: String, title: String, message: String) -> some View {
        List {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(icon.contains("exclamationmark") ? .orange : .blue)
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let synchronizationMessage = store.synchronizationMessage {
                    Text(synchronizationMessage)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }

                if store.isReachable {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        if store.isRefreshing {
                            ProgressView()
                        } else {
                            Label("Try Again", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(store.isRefreshing)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            SoftwareNoticesButton()
        }
    }

    private var checkingView: some View {
        List {
            VStack(spacing: 10) {
                ProgressView()
                Text("Checking access")
                    .font(.headline)
                Text("Kanban Tasker is confirming workspace access on your iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            SoftwareNoticesButton()
        }
    }
}

private struct WatchInitialSynchronizationView: View {
    let store: WatchAgendaStore

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let synchronizationMessage = store.synchronizationMessage,
               !store.isInitialSynchronizing {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Couldn’t sync")
                        .font(.headline)
                    Text(synchronizationMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label("Try Again", systemImage: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshing)
                }
                .padding()
            } else {
                ProgressView()
                    .controlSize(.large)
                    .accessibilityLabel("Syncing from iPhone")
            }
        }
    }
}

private struct WatchTaskRow: View {
    let task: WidgetTaskSnapshot
    let showsWorkspace: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Capsule()
                .fill(priorityColor)
                .frame(width: 3, height: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .font(.headline)
                    .lineLimit(2)

                if let date = task.displayDate {
                    Label {
                        Text(date, style: .time)
                    } icon: {
                        Image(systemName: "calendar")
                    }
                    .font(.caption2)
                    .foregroundStyle(date < Date() ? .red : .secondary)
                }

                HStack(spacing: 5) {
                    if showsWorkspace, let workspace = task.workspaceName {
                        Text(workspace)
                            .lineLimit(1)
                    } else if let board = task.boardName {
                        Text(board)
                            .lineLimit(1)
                    }

                    if let count = task.checklistCount, count > 0 {
                        Label("\(task.completedChecklistCount ?? 0)/\(count)", systemImage: "checklist")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var priorityColor: Color {
        switch task.priority?.lowercased() {
        case "high": .red
        case "medium": .orange
        case "low": .blue
        default: .secondary
        }
    }
}

private struct WatchTaskDetailView: View {
    let task: WidgetTaskSnapshot
    let store: WatchAgendaStore
    let phoneInstallationID: UUID
    let snapshotRevision: UInt64

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title)
                        .font(.headline)
                    if let description = task.taskDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !description.isEmpty {
                        Text(description)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .privacySensitive()
            }

            metadataSection
            datesSection
            checklistSection
            tagsSection

            Section {
                Label("Open on iPhone to edit this task.", systemImage: "iphone")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Task")
        .task(id: snapshotRevision) {
            await store.loadTaskDetail(
                taskID: task.id,
                expectedPhoneInstallationID: phoneInstallationID,
                expectedSnapshotRevision: snapshotRevision
            )
        }
        .onDisappear {
            store.closeTaskDetail(
                taskID: task.id,
                expectedPhoneInstallationID: phoneInstallationID,
                expectedSnapshotRevision: snapshotRevision
            )
        }
    }

    @ViewBuilder
    private var metadataSection: some View {
        Section("Location") {
            if let workspace = task.workspaceName {
                detailRow("Workspace", workspace, icon: "square.grid.2x2")
            }
            if let board = task.boardName {
                detailRow("Board", board, icon: "rectangle.3.group")
            }
            if let column = task.columnName {
                detailRow("Column", column, icon: "rectangle.split.3x1")
            }
            if let priority = task.priority, !priority.isEmpty, priority.lowercased() != "none" {
                detailRow("Priority", priority.capitalized, icon: "flag")
            }
        }
        .privacySensitive()
    }

    @ViewBuilder
    private var datesSection: some View {
        if task.startAt != nil || task.dueAt != nil || task.endAt != nil {
            Section("Dates") {
                if let start = task.startAt {
                    dateRow("Start", start)
                }
                if let due = task.dueAt {
                    dateRow("Due", due)
                }
                if let end = task.endAt {
                    dateRow("End", end)
                }
            }
            .privacySensitive()
        }
    }

    @ViewBuilder
    private var checklistSection: some View {
        if store.snapshot?.isServerOrdered == true {
            Section("Checklist") {
                if let page = store.taskDetail, page.request.taskID == task.id {
                    Text("\(page.completedCount) of \(page.totalCount) complete")
                        .font(.footnote)
                    ForEach(page.items) { item in
                        Label(item.title, systemImage: item.isComplete ? "checkmark.circle.fill" : "circle")
                            .strikethrough(item.isComplete)
                            .font(.footnote)
                    }
                    Button("Previous checklist rows") {
                        Task { await store.loadTaskDetail(taskID: task.id, forward: false, expectedPageRequestID: page.request.requestID) }
                    }
                    .disabled(store.isLoadingTaskDetail || !page.hasPrevious)
                    .frame(minHeight: 44)
                    Button("Next checklist rows") {
                        Task { await store.loadTaskDetail(taskID: task.id, forward: true, expectedPageRequestID: page.request.requestID) }
                    }
                    .disabled(store.isLoadingTaskDetail || !page.hasMore)
                    .frame(minHeight: 44)
                }
                if store.isLoadingTaskDetail { ProgressView("Loading checklist") }
                if let message = store.taskDetailMessage { Text(message).font(.footnote) }
                Button("Refresh checklist") {
                    Task {
                        await store.loadTaskDetail(
                            taskID: task.id,
                            expectedPhoneInstallationID: phoneInstallationID,
                            expectedSnapshotRevision: snapshotRevision
                        )
                    }
                }
                .disabled(store.isLoadingTaskDetail)
                .frame(minHeight: 44)
            }
            .privacySensitive()
        } else if let items = task.checklistItems, !items.isEmpty {
            Section("Checklist") {
                ForEach(items.sorted { $0.position < $1.position }) { item in
                    Label {
                        Text(item.title)
                            .strikethrough(item.isComplete)
                    } icon: {
                        Image(systemName: item.isComplete ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(item.isComplete ? .green : .secondary)
                    }
                    .font(.footnote)
                }
            }
            .privacySensitive()
        } else if let count = task.checklistCount, count > 0 {
            Section("Checklist") {
                Label("\(task.completedChecklistCount ?? 0) of \(count) complete", systemImage: "checklist")
                    .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private var tagsSection: some View {
        if !task.tags.isEmpty {
            Section("Tags") {
                ForEach(task.tags, id: \.self) { tag in
                    Label(tag, systemImage: "tag")
                        .font(.footnote)
                }
            }
            .privacySensitive()
        }
    }

    private func detailRow(_ label: String, _ value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(label, systemImage: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.footnote)
        }
    }

    private func dateRow(_ label: String, _ date: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.footnote)
        }
    }
}

private struct WatchMissingTaskView: View {
    var body: some View {
        ContentUnavailableView(
            "Task unavailable",
            systemImage: "checkmark.circle",
            description: Text("The task is no longer in the synced agenda.")
        )
        .navigationTitle("Task")
    }
}
