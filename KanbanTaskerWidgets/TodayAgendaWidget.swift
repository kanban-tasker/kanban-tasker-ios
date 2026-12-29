import SwiftUI
import WidgetKit

private let todayWidgetURL = WidgetLinkScheme.today

struct TodayAgendaWidget: Widget {
    private let kind = "TodayAgenda"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TodayAgendaProvider()) { entry in
            TodayAgendaWidgetView(entry: entry)
        }
        .configurationDisplayName("Today Agenda")
        .description("See your next due Kanban Tasker work.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

private struct TodayAgendaEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetAgendaSnapshot
}

private struct TodayAgendaProvider: TimelineProvider {
    func placeholder(in context: Context) -> TodayAgendaEntry {
        TodayAgendaEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (TodayAgendaEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TodayAgendaEntry>) -> Void) {
        let entry = loadEntry()
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }

    private func loadEntry() -> TodayAgendaEntry {
        let snapshot = (try? WidgetAgendaSnapshotStore.read()) ?? .signedOut
        return TodayAgendaEntry(date: Date(), snapshot: snapshot)
    }
}

private struct TodayAgendaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: TodayAgendaEntry

    var body: some View {
        content
            .containerBackground(Color.black, for: .widget)
            .widgetURL(todayWidgetURL)
    }

    @ViewBuilder
    private var content: some View {
        switch entry.snapshot.state {
        case .ready:
            readyContent
        case .empty:
            EmptyWidgetStateView(
                title: "No upcoming tasks",
                message: entry.snapshot.scopeLabel
            )
        case .checking, .signedOut, .locked, .unavailable:
            EmptyWidgetStateView(
                title: "Open Kanban Tasker",
                message: entry.snapshot.message ?? "Refresh your agenda in the app."
            )
        }
    }

    @ViewBuilder
    private var readyContent: some View {
        let tasks = entry.snapshot.tasks
        switch family {
        case .systemSmall:
            SmallAgendaView(task: tasks.first, scopeLabel: entry.snapshot.scopeLabel)
        case .systemLarge:
            LargeAgendaView(tasks: tasks, scopeLabel: entry.snapshot.scopeLabel, totalTaskCount: entry.snapshot.fullTaskCount)
        case .accessoryRectangular:
            AccessoryAgendaView(task: tasks.first)
        default:
            MediumAgendaView(tasks: tasks, scopeLabel: entry.snapshot.scopeLabel, totalTaskCount: entry.snapshot.fullTaskCount)
        }
    }
}

private struct SmallAgendaView: View {
    let task: WidgetTaskSnapshot?
    let scopeLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Next due")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)

            if let task {
                Text(task.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
                    .minimumScaleFactor(0.78)

                Spacer(minLength: 2)

                HStack(spacing: 6) {
                    if let date = task.displayDate {
                        Image(systemName: "calendar")
                        Text(date, style: .time)
                    }
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)

                PriorityBadge(priority: task.priority)
            } else {
                Text("No upcoming tasks")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(3)

                Spacer()

                Text(scopeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct MediumAgendaView: View {
    let tasks: [WidgetTaskSnapshot]
    let scopeLabel: String
    var totalTaskCount: Int? = nil

    var body: some View {
        let visibleTasks = Array(tasks.prefix(2))
        let remainingCount = max((totalTaskCount ?? tasks.count) - visibleTasks.count, 0)

        VStack(alignment: .leading, spacing: 7) {
            header
                .frame(height: 14)

            ForEach(visibleTasks) { task in
                Link(destination: task.deepLinkURL ?? todayWidgetURL) {
                    WidgetTaskRow(task: task, showsChecklist: true)
                }
                .buttonStyle(.plain)
            }

            if remainingCount > 0 {
                Link(destination: todayWidgetURL) {
                    Text("+\(remainingCount) more")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Label("Today Agenda", systemImage: "checkmark.rectangle.stack")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.blue)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 6)

            Text(scopeLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .truncationMode(.middle)
        }
    }
}

private struct LargeAgendaView: View {
    let tasks: [WidgetTaskSnapshot]
    let scopeLabel: String
    var totalTaskCount: Int? = nil

    var body: some View {
        let visibleTasks = Array(tasks.prefix(5))
        let remainingCount = max((totalTaskCount ?? tasks.count) - visibleTasks.count, 0)

        VStack(alignment: .leading, spacing: 7) {
            header
                .frame(height: 14)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(visibleTasks) { task in
                    Link(destination: task.deepLinkURL ?? todayWidgetURL) {
                        WidgetTaskRow(task: task, showsChecklist: true)
                    }
                    .buttonStyle(.plain)
                }
            }

            if remainingCount > 0 {
                Link(destination: todayWidgetURL) {
                    Text("+\(remainingCount) more")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Label("Today Agenda", systemImage: "checkmark.rectangle.stack")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.blue)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 6)

            Text(scopeLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .truncationMode(.middle)
        }
    }
}

private struct WidgetTaskRow: View {
    let task: WidgetTaskSnapshot
    let showsChecklist: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(priorityColor(task.priority))
                .frame(width: 4)

            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                if let context = contextText {
                    Text(context)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    if let date = task.displayDate {
                        Label(date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                    }
                    if showsChecklist, let count = task.checklistCount, count > 0 {
                        Label("\(task.completedChecklistCount ?? 0)/\(count)", systemImage: "checklist")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            PriorityBadge(priority: task.priority)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var contextText: String? {
        [task.workspaceName, task.boardName, task.columnName]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " - ")
            .nilIfEmpty
    }
}

private struct AccessoryAgendaView: View {
    let task: WidgetTaskSnapshot?

    var body: some View {
        if let task {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.headline)
                    .lineLimit(1)
                if let date = task.displayDate {
                    Text(date, style: .time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Text("No upcoming tasks")
                .font(.headline)
                .lineLimit(2)
        }
    }
}

private struct EmptyWidgetStateView: View {
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "checkmark.rectangle.stack")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.blue)

            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(4)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct PriorityBadge: View {
    let priority: String?

    var body: some View {
        if let priority, !priority.isEmpty {
            Text(priority.capitalized)
                .font(.caption2.weight(.bold))
                .foregroundStyle(priorityColor(priority))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(priorityColor(priority).opacity(0.16), in: Capsule())
        }
    }
}

private func priorityColor(_ priority: String?) -> Color {
    switch priority?.lowercased() {
    case "high": return .red
    case "medium": return .orange
    case "low": return .green
    default: return .secondary
    }
}

private extension WidgetAgendaSnapshot {
    static var placeholder: WidgetAgendaSnapshot {
        WidgetAgendaSnapshot(
            generatedAt: Date(),
            state: .ready,
            scopeLabel: "All workspaces",
            selectedWorkspaceName: "Design",
            message: nil,
            tasks: [
                WidgetTaskSnapshot(
                    id: 1,
                    workspaceId: 1,
                    workspaceName: "Design",
                    title: "Review launch checklist",
                    boardName: "Product",
                    columnName: "Today",
                    priority: "high",
                    dueAt: Date().addingTimeInterval(1800),
                    startAt: nil,
                    endAt: nil,
                    checklistCount: 4,
                    completedChecklistCount: 2,
                    tags: ["Launch"]
                )
            ]
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
