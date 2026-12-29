import SwiftUI

enum AgendaDetailPreference {
    static let board = "Board.Tasks.Detailed"
    static let today = "Agenda.Today.Detailed"
    static let myPlate = "Agenda.MyPlate.Detailed"
    static let calendar = "Agenda.Calendar.Detailed"
}

enum AgendaDetailMetrics {
    // Pointer rows use native desktop density; touch rows retain a 44-point target.
    static var rowHeight: CGFloat {
        #if os(macOS)
            28
        #else
            44
        #endif
    }
}

enum AgendaDetailCopy {
    static func moreChecklist(_ count: Int) -> String {
        count == 1 ? "+1 more checklist item" : "+\(count) more checklist items"
    }

    static func moreTags(_ count: Int) -> String {
        count == 1 ? "+1 more tag" : "+\(count) more tags"
    }
}

struct AgendaDetailMenu: View {
    @Binding var detailed: Bool

    var body: some View {
        Menu {
            Picker("Task display", selection: $detailed) {
                Label("Compact", systemImage: "rectangle.compress.vertical").tag(false)
                Label("Detailed", systemImage: "checklist").tag(true)
            }
            .pickerStyle(.inline)
        } label: {
            Label("View", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.semibold))
                .ktMinimumInteractionTarget()
        }
        .accessibilityLabel("Task display")
        .accessibilityValue(detailed ? "Detailed" : "Compact")
        .accessibilityIdentifier("AgendaTaskDisplay")
        .help("Choose compact or detailed task cards")
    }
}

struct AgendaInlineChecklist: View {
    @Environment(WorkspaceStore.self) private var store

    var task: KanbanTask
    var onOpen: () -> Void
    // Native drag sources host their content outside the SwiftUI scroll tree.
    // Their outer card supplies visibility so offscreen lanes never prefetch.
    var externalVisibility: Bool? = nil

    @State private var registration = UUID()
    @State private var visible = false
    @State private var expandedLocal = false
    @State private var expandedChecklist = false

    private var key: AgendaChecklistCache.Key {
        .init(workspaceID: task.workspaceId ?? store.selectedWorkspaceId, taskID: task.id)
    }

    private var entry: AgendaChecklistCache.Entry? {
        store.agendaChecklist.owner == store.agendaChecklistIdentity ? store.agendaChecklist.entries[key] : nil
    }

    private var identity: String { "\(store.agendaChecklistIdentity):\(key):\(store.taskDataRevision)" }

    var body: some View {
        Group {
            if store.usesBoundedDiscoveryCatalogs {
                hostedChecklist
            } else if let steps = task.steps, !steps.isEmpty {
                ChecklistStepPreview(steps: steps, limit: 3, isExpanded: $expandedLocal) { step in
                    Task { await store.toggleChecklistStep(step, for: task) }
                }
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { value in
            guard externalVisibility == nil else { return }
            visible = value
            register()
        }
        .onChange(of: externalVisibility, initial: true) { _, value in
            guard let value else { return }
            visible = value
            register()
        }
        .task(id: identity) { register() }
        .onDisappear {
            visible = false
            store.agendaChecklist.unregister(registration)
        }
    }

    @ViewBuilder private var hostedChecklist: some View {
        if let entry, entry.total != nil {
            VStack(alignment: .leading, spacing: 0) {
                Text(
                    "Checklist · \(entry.completed ?? task.effectiveCompletedChecklistCount)/\(entry.total ?? task.effectiveChecklistCount)"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

                ForEach(expandedChecklist ? entry.items : Array(entry.items.prefix(3))) { step in
                    Button {
                        Task { await store.agendaChecklist.toggle(step.id, key: key) }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: step.isComplete ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(step.isComplete ? .green : .secondary)

                            Text(step.title.isEmpty ? "Checklist item" : step.title)
                                .foregroundStyle(step.isComplete ? .secondary : .primary)
                                .strikethrough(step.isComplete)
                                .multilineTextAlignment(.leading)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }
                        .font(.subheadline)
                        .frame(minHeight: AgendaDetailMetrics.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(entry.savingStepIDs.contains(step.id) || entry.error != nil)
                    .accessibilityLabel(step.title.isEmpty ? "Checklist item" : step.title)
                    .accessibilityValue(step.isComplete ? "Completed" : "Not completed")
                    .accessibilityHint("Double-tap to change completion")
                }

                expansionControls(entry)

                if let error = entry.error {
                    recovery(error)
                }
            }
        } else if let error = entry?.error {
            recovery(error)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text("Checklist · \(task.effectiveCompletedChecklistCount)/\(task.effectiveChecklistCount)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ProgressView().controlSize(.mini)
                }

                ForEach(0..<min(3, max(1, task.effectiveChecklistCount)), id: \.self) { index in
                    HStack(spacing: 10) {
                        Image(systemName: "circle").foregroundStyle(.quaternary)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(.quaternary)
                            .frame(maxWidth: index == 1 ? 160 : 120, minHeight: 8, maxHeight: 8)
                        Spacer(minLength: 0)
                    }
                    .font(.subheadline)
                    .frame(minHeight: AgendaDetailMetrics.rowHeight)
                    .accessibilityHidden(true)
                }

                if task.effectiveChecklistCount > 3 {
                    Text(AgendaDetailCopy.moreChecklist(task.effectiveChecklistCount - 3))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .frame(minHeight: AgendaDetailMetrics.rowHeight)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading checklist")
        }
    }

    private func expansionControls(_ entry: AgendaChecklistCache.Entry) -> some View {
        let shown = expandedChecklist ? entry.items.count : min(3, entry.items.count)
        let remaining = max(0, (entry.total ?? 0) - shown)
        let canReveal = entry.items.count > shown || entry.canExpand

        return FlowLayout(spacing: 10, constrainToWidth: true) {
            if remaining > 0 {
                Button {
                    if entry.items.count > shown {
                        expandedChecklist = true
                    } else if entry.canExpand {
                        expandedChecklist = true
                        store.agendaChecklist.request(key, revision: store.taskDataRevision, expand: true)
                    } else {
                        onOpen()
                    }
                } label: {
                    Text(canReveal ? AgendaDetailCopy.moreChecklist(remaining) : "Open full checklist")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: AgendaDetailMetrics.rowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(entry.error != nil)
                .accessibilityValue(entry.limit > entry.loadedLimit ? "Loading more checklist items" : "")
            }

            if expandedChecklist, entry.items.count > 3 {
                Button {
                    expandedChecklist = false
                } label: {
                    Text("Show fewer")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: AgendaDetailMetrics.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityLabel("Show fewer checklist items")
            }
        }
    }

    private func recovery(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                Button {
                    store.agendaChecklist.request(key, revision: store.taskDataRevision)
                } label: {
                    Text("Refresh checklist")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(
                    entry?.isLoading == true || entry?.isSaving == true
                        || (entry?.retryAt.map { $0 > context.date } ?? false))
            }
        }
    }

    private func register() {
        guard visible, store.usesBoundedDiscoveryCatalogs, key.workspaceID > 0, key.taskID > 0,
              !store.taskWasDeleted(key.taskID, workspaceID: key.workspaceID) else {
            store.agendaChecklist.unregister(registration)
            return
        }

        store.configureAgendaChecklist()
        store.agendaChecklist.register(registration, key: key, revision: store.taskDataRevision)
    }
}
