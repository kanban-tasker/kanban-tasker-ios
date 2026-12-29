import SwiftUI
import WidgetKit

struct WatchAgendaComplication: Widget {
    private let kind = "WatchAgendaComplication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WatchAgendaTimelineProvider()) { entry in
            WatchAgendaComplicationView(entry: entry)
        }
        .configurationDisplayName("Kanban Agenda")
        .description("See what needs your attention next.")
        .supportedFamilies([
            .accessoryInline,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryCorner
        ])
    }
}

struct WatchAgendaEntry: TimelineEntry {
    let date: Date
    let envelope: WatchAgendaEnvelope?
}

struct WatchAgendaTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchAgendaEntry {
        WatchAgendaEntry(date: Date(), envelope: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchAgendaEntry) -> Void) {
        completion(loadEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchAgendaEntry>) -> Void) {
        let entry = loadEntry()
        let refresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date())
            ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(refresh)))
    }

    private func loadEntry() -> WatchAgendaEntry {
        let envelope = try? WatchAgendaEnvelopeStore.read()
        return WatchAgendaEntry(date: Date(), envelope: envelope)
    }
}

struct WatchAgendaComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchAgendaEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                inlineView
            case .accessoryCircular:
                circularView
            case .accessoryCorner:
                cornerView
            default:
                rectangularView
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(nextTask.map { WatchAgendaRoute.task($0.id).url } ?? WatchAgendaRoute.agenda.url)
        .privacySensitive()
    }

    private var tasks: [WidgetTaskSnapshot] {
        guard entry.envelope?.snapshot.state == .ready else { return [] }
        return entry.envelope?.snapshot.tasks ?? []
    }

    private var todayCount: Int {
        tasks.filter {
            WatchAgendaTaskGrouping.section(for: $0, now: entry.date) != .upcoming
        }.count
    }

    private var nextTask: WidgetTaskSnapshot? {
        WidgetAgendaSnapshotStore.orderedTasks(tasks, now: entry.date).first
    }

    @ViewBuilder
    private var inlineView: some View {
        if let nextTask {
            Label(nextTask.title, systemImage: "checkmark.rectangle.stack")
        } else {
            Label(emptyLabel, systemImage: "checkmark.circle")
        }
    }

    private var circularView: some View {
        VStack(spacing: 0) {
            Image(systemName: "checkmark.rectangle.stack")
            Text("\(todayCount)")
                .font(.headline)
        }
        .accessibilityLabel("\(todayCount) tasks need attention")
    }

    private var cornerView: some View {
        Image(systemName: "checkmark.rectangle.stack")
            .widgetLabel {
                Text("\(todayCount)")
            }
            .accessibilityLabel("\(todayCount) tasks need attention")
    }

    @ViewBuilder
    private var rectangularView: some View {
        if let nextTask {
            VStack(alignment: .leading, spacing: 2) {
                Label("Next task", systemImage: "checkmark.rectangle.stack")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                Text(nextTask.title)
                    .font(.headline)
                    .lineLimit(2)
                if let date = nextTask.displayDate {
                    Text(date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            Label(emptyLabel, systemImage: "checkmark.circle")
                .font(.headline)
        }
    }

    private var emptyLabel: String {
        switch entry.envelope?.snapshot.state {
        case .signedOut:
            "Sign in on iPhone"
        case .locked:
            "Workspace locked"
        case .unavailable:
            "Open iPhone app"
        case .checking:
            "Checking access"
        case .empty, .ready, nil:
            "Agenda clear"
        }
    }
}

private extension WatchAgendaEnvelope {
    static var placeholder: WatchAgendaEnvelope {
        let task = WidgetTaskSnapshot(
            id: 1,
            workspaceId: 1,
            workspaceName: "Personal",
            title: "Review today's plan",
            boardName: "Launch",
            columnName: "Ready",
            priority: "high",
            dueAt: Date().addingTimeInterval(3_600),
            startAt: nil,
            endAt: nil,
            checklistCount: 3,
            completedChecklistCount: 1,
            tags: ["Focus"]
        )
        return WatchAgendaEnvelope(
            phoneInstallationID: UUID(),
            revision: 1,
            totalTaskCount: 1,
            snapshot: WidgetAgendaSnapshot(
                generatedAt: Date(),
                state: .ready,
                scopeLabel: "Personal",
                selectedWorkspaceName: "Personal",
                message: nil,
                tasks: [task]
            )
        )
    }
}
