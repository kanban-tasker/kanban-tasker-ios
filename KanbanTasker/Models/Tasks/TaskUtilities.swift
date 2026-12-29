import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum TagFormatting {
    nonisolated static func split(_ tags: String?) -> [String] {
        (tags ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    nonisolated static func join(_ tags: [String]) -> String {
        var seen = Set<String>()
        return tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { seen.insert($0.lowercased()).inserted }
            .joined(separator: ", ")
    }
}

extension KanbanTask {
    /// Only a bare, exact UTC midnight is a floating day in the Kanban API.
    /// Keep the wire value intact for saves, versioned paging and raw-due sorting.
    nonisolated var hasDateOnlyDue: Bool {
        guard startAt == nil, endAt == nil, let dueAt else { return false }
        return TaskDateDefaults.utcCalendar.startOfDay(for: dueAt) == dueAt
    }

    nonisolated func displayDueDate(calendar: Calendar = .current) -> Date? {
        guard hasDateOnlyDue, let dueAt else { return dueAt }
        var utc = calendar
        utc.timeZone = .gmt
        return calendar.date(from: utc.dateComponents([.era, .year, .month, .day], from: dueAt))
    }
}

enum TaskDateGrouping {
    nonisolated static func dueText(_ task: KanbanTask, calendar: Calendar = .current) -> String? {
        guard let date = task.dueAt else { return nil }
        let allDay = task.hasDateOnlyDue
        var style = Date.FormatStyle(date: .abbreviated, time: allDay ? .omitted : .shortened)
        style.calendar = calendar
        style.timeZone = allDay ? .gmt : calendar.timeZone
        return date.formatted(style)
    }

    nonisolated static func metadataDueText(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    nonisolated static func accessibleDueText(_ task: KanbanTask, now: Date = Date()) -> String {
        guard let label = dueText(task) else { return "No due date" }
        return "\(isOverdue(task, now: now) ? "Overdue" : "Due"), \(label)"
    }

    nonisolated static func isToday(_ date: Date?, calendar: Calendar = .current) -> Bool {
        guard let date else { return false }
        return calendar.isDateInToday(date)
    }

    nonisolated static func isOverdue(_ task: KanbanTask, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard task.isActive, task.finishedAt == nil, let due = task.displayDueDate(calendar: calendar) else { return false }
        return task.hasDateOnlyDue ? calendar.compare(due, to: now, toGranularity: .day) == .orderedAscending : due < now
    }

    nonisolated static func overdueDetailText(
        _ task: KanbanTask,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard isOverdue(task, now: now, calendar: calendar), let dueAt = task.displayDueDate(calendar: calendar) else { return nil }

        // Count complete calendar days, not midnight boundaries or fixed 24-hour
        // intervals, so a daylight-saving change does not misstate the duration.
        let days = calendar.dateComponents([.day], from: dueAt, to: task.hasDateOnlyDue ? calendar.startOfDay(for: now) : now).day ?? 0

        if days < 1 { return "Overdue by less than a day" }
        if days == 1 { return "Overdue by 1 day" }
        return "Overdue by \(days) days"
    }

    nonisolated static func isUpcoming(_ task: KanbanTask, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard task.isActive, let dueAt = task.displayDueDate(calendar: calendar) else { return false }
        let todayEnd = calendar.date(bySettingHour: 23, minute: 59, second: 59, of: now) ?? now
        let weekEnd = calendar.date(byAdding: .day, value: 7, to: todayEnd) ?? todayEnd
        return dueAt > todayEnd && dueAt <= weekEnd
    }

    nonisolated static func compareDueThenPriority(_ left: KanbanTask, _ right: KanbanTask) -> Bool {
        let leftDue = left.dueAt ?? .distantFuture
        let rightDue = right.dueAt ?? .distantFuture
        if leftDue != rightDue {
            return leftDue < rightDue
        }
        return left.effectivePriority.rank < right.effectivePriority.rank
    }
}

enum TaskWorkspaceContextPolicy {
    nonisolated static func displayName(
        _ workspaceName: String?,
        showsWorkspaceContext: Bool
    ) -> String? {
        guard showsWorkspaceContext else { return nil }
        let trimmedName = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedName.isEmpty ? nil : trimmedName
    }

    nonisolated static func contextualName(
        _ name: String,
        workspaceName: String?,
        showsWorkspaceContext: Bool
    ) -> String {
        guard let workspaceName = displayName(
            workspaceName,
            showsWorkspaceContext: showsWorkspaceContext
        ) else {
            return name
        }
        return "\(workspaceName) - \(name)"
    }
}

nonisolated struct TodayTaskBuckets: Sendable {
    var dueToday: [KanbanTask]
    var attention: [KanbanTask]
    var upcoming: [KanbanTask]
    var highPriority: [KanbanTask]

    init(tasks: [KanbanTask], now: Date = Date(), calendar: Calendar = .current) {
        let activeTasks = tasks.filter { $0.isActive && $0.finishedAt == nil }
        let weekEnd = calendar.date(byAdding: .day, value: 7, to: now) ?? now

        dueToday = activeTasks
            .filter { task in
                guard let dueAt = task.displayDueDate(calendar: calendar) else { return false }
                return calendar.isDate(dueAt, inSameDayAs: now)
            }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)

        attention = activeTasks
            .filter { TaskDateGrouping.isOverdue($0, now: now, calendar: calendar) }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)

        upcoming = activeTasks
            .filter { task in
                guard let dueAt = task.displayDueDate(calendar: calendar) else { return false }
                if task.hasDateOnlyDue {
                    return dueAt >= calendar.startOfDay(for: now) && dueAt <= weekEnd
                }
                return dueAt >= now && dueAt <= weekEnd
            }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)

        highPriority = activeTasks
            .filter { $0.effectivePriority == .high }
            .sorted(by: TaskDateGrouping.compareDueThenPriority)
    }

    init(agenda: TodayAgenda, fallbackWorkspaceId: Int?, now: Date = Date(), calendar: Calendar = .current) {
        self.init(
            tasks: Self.deduplicatedAgendaTasks(agenda, fallbackWorkspaceId: fallbackWorkspaceId),
            now: now,
            calendar: calendar
        )
    }

    static func deduplicatedAgendaTasks(_ agenda: TodayAgenda, fallbackWorkspaceId: Int?) -> [KanbanTask] {
        var seen = Set<AgendaTaskKey>()
        var tasks: [KanbanTask] = []
        for task in agenda.dueToday + agenda.overdue + agenda.upcoming + agenda.highPriority {
            let key = AgendaTaskKey(workspaceId: task.workspaceId ?? fallbackWorkspaceId ?? -1, taskId: task.id)
            guard seen.insert(key).inserted else { continue }
            tasks.append(task)
        }
        return tasks
    }

    private struct AgendaTaskKey: Hashable {
        var workspaceId: Int
        var taskId: Int
    }
}

enum ColorParser {
    nonisolated static func color(hex: String?) -> Color {
        resolvedColor(hex: hex) ?? .accentColor
    }

    /// Missing metadata is not a blue tag. Tag surfaces use this optional form
    /// while their bounded, workspace-owned color lookup is still unresolved.
    nonisolated static func resolvedColor(hex: String?) -> Color? {
        guard let hex else { return nil }
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard let value = Int(cleaned, radix: 16) else { return nil }
        let red: Double
        let green: Double
        let blue: Double
        switch cleaned.count {
        case 6:
            red = Double((value >> 16) & 0xFF) / 255
            green = Double((value >> 8) & 0xFF) / 255
            blue = Double(value & 0xFF) / 255
        default:
            return nil
        }
        return Color(red: red, green: green, blue: blue)
    }

    @MainActor
    static func hex(from color: Color) -> String? {
        #if canImport(UIKit)
        let resolved = UIColor(color)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        #elseif canImport(AppKit)
        guard let resolved = NSColor(color).usingColorSpace(.deviceRGB) else { return nil }
        let red = resolved.redComponent
        let green = resolved.greenComponent
        let blue = resolved.blueComponent
        #else
        return nil
        #endif

        return String(
            format: "#%02X%02X%02X",
            Int((red * 255).rounded()),
            Int((green * 255).rounded()),
            Int((blue * 255).rounded())
        )
    }

    nonisolated static func normalizedHex(_ hex: String?) -> String {
        let cleaned = (hex ?? "").trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, Int(cleaned, radix: 16) != nil else { return "#0C66E4" }
        return "#\(cleaned.uppercased())"
    }
}

struct TaskAppointment: Identifiable, Hashable, Sendable {
    var id: Int
    var task: KanbanTask
    var boardName: String
    var columnName: String
    var start: Date
    var end: Date
    var isAllDay: Bool

    var title: String {
        "\(task.title.isEmpty ? "Untitled task" : task.title) - \(boardName)"
    }

    var contextText: String {
        if let workspaceName = task.workspaceName, !workspaceName.isEmpty {
            return "\(workspaceName) - \(boardName) - \(columnName)"
        }
        return "\(boardName) - \(columnName)"
    }
}

enum SchedulerBuilder {
    nonisolated static func appointments(tasks: [KanbanTask], boards: [Board], columnsByBoard: [Int: [KanbanColumn]]) -> [TaskAppointment] {
        let boardNames = Dictionary(uniqueKeysWithValues: boards.map { ($0.id, $0.name) })
        return tasks.compactMap { task in
            guard task.isActive, task.dueAt != nil || task.startAt != nil else { return nil }
            let due = task.displayDueDate() ?? Date()
            let start = task.startAt ?? due
            var end = task.endAt ?? due.addingTimeInterval(30 * 60)
            if end <= start {
                end = start.addingTimeInterval(30 * 60)
            }
            let column = columnsByBoard[task.boardId]?.first { $0.columnName == task.category }
            return TaskAppointment(
                id: task.id,
                task: task,
                boardName: task.boardName ?? boardNames[task.boardId] ?? "Unknown board",
                columnName: task.columnName ?? column?.columnName ?? task.category,
                start: start,
                end: end,
                isAllDay: task.hasDateOnlyDue
            )
        }
        .sorted { $0.start < $1.start }
    }
}

struct SchedulerDayGroup: Identifiable, Hashable, Sendable {
    var date: Date
    var appointments: [TaskAppointment]

    var id: Date { date }
}

enum SchedulerAppointmentGrouping {
    nonisolated static func monthGroups(
        appointments: [TaskAppointment],
        selectedDate: Date,
        calendar: Calendar = .current
    ) -> [SchedulerDayGroup] {
        let monthAppointments = appointments.filter {
            calendar.isDate($0.start, equalTo: selectedDate, toGranularity: .month)
        }
        let grouped = Dictionary(grouping: monthAppointments) {
            calendar.startOfDay(for: $0.start)
        }
        return grouped
            .map { date, appointments in
                SchedulerDayGroup(date: date, appointments: appointments.sorted { $0.start < $1.start })
            }
            .sorted { $0.date < $1.date }
    }
}
