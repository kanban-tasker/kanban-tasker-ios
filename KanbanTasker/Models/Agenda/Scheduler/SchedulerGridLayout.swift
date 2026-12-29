import Foundation

nonisolated enum SchedulerDisplayStyle: String, CaseIterable, Identifiable {
    case agenda = "Agenda"
    case timeGrid = "Time Grid"
    var id: String { rawValue }
}

/// Presentation identity is an occurrence, not a task: recurring tasks can appear more than once.
nonisolated struct SchedulerGridEntry: Identifiable, Sendable, Equatable {
    let id: Int
    let title: String
    let context: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let isDeadline: Bool
    let priority: Priority

    init(_ occurrence: SchedulerOccurrence) {
        id = occurrence.id
        title = occurrence.title.isEmpty ? "Untitled task" : occurrence.title
        context = occurrence.contextText
        start = occurrence.startsAt
        // Due and Start are anchor-date markers. Their server display intervals
        // are not work durations and must not spill into another civil day.
        // Keep Start distinct from Due so it retains its normal time label.
        isDeadline = occurrence.kind == "Due"
        end = isDeadline || occurrence.kind == "Start" ? start : max(start, occurrence.endsAt)
        isAllDay = occurrence.isAllDay
        priority = occurrence.effectivePriority
    }

    @MainActor init(_ appointment: TaskAppointment) {
        id = appointment.id
        title = appointment.task.title.isEmpty ? "Untitled task" : appointment.task.title
        context = appointment.contextText
        start = appointment.start
        isDeadline = appointment.task.startAt == nil
        end = isDeadline ? start : max(start, appointment.task.endAt ?? appointment.task.dueAt ?? start)
        isAllDay = appointment.isAllDay
        priority = appointment.task.effectivePriority
    }

    init(id: Int, title: String, context: String = "", start: Date, end: Date,
         isAllDay: Bool = false, isDeadline: Bool = false, priority: Priority = .none) {
        self.id = id; self.title = title; self.context = context; self.start = start; self.end = end
        self.isAllDay = isAllDay; self.isDeadline = isDeadline; self.priority = priority
    }

    func intersects(_ day: DateInterval) -> Bool {
        if isDeadline || end <= start { return start >= day.start && start < day.end }
        return start < day.end && end > day.start
    }
}

/// Pure layout; no API calls, mutations, local recurrence expansion, or guessed task durations.
nonisolated enum SchedulerGridLayout {
    /// Preserve readable date digits and touch targets instead of squeezing seven
    /// columns into a narrow or large-text viewport. The fallback still opens Day.
    static func monthUsesDayList(width: Double, minimumDayWidth: Double) -> Bool {
        width < max(44, minimumDayWidth) * 7 + 6
    }

    static func monthCount(dayKey: String, summary: [String: Int]?, loadedCount: Int, isStale: Bool) -> Int? {
        guard !isStale else { return nil }
        // Sparse authoritative summaries omit empty days. Only a wholly absent
        // summary (local schedules) may use the loaded occurrence count.
        if let summary { return summary[dayKey] ?? 0 }
        return loadedCount
    }
    /// Keep the all-day rail bounded even in short windows and at accessibility text sizes.
    static func allDayPreviewLimit(width: Double, height: Double, rowHeight: Double,
                                   accessibility: Bool) -> Int {
        let maximum = accessibility ? 1 : (width < 700 ? 2 : 3)
        let budget = max(0, height * 0.4 - 44 - (accessibility ? 40 : 20))
        // A short viewport may have no room for previews. The control then uses
        // one all-day count button, retaining access without starving the hours.
        return max(0, min(maximum, Int(budget / max(44, rowHeight + 4))))
    }
    struct Placement: Identifiable {
        let entry: SchedulerGridEntry
        let top: Double
        let height: Double
        var lane: Int
        var laneCount: Int
        var id: Int { entry.id }
    }

    static func days(containing date: Date, mode: SchedulerMode, calendar: Calendar) -> [Date] {
        guard let interval = calendar.dateInterval(of: mode.component, for: date) else { return [] }
        var result: [Date] = [], cursor = interval.start
        while cursor < interval.end, result.count < 31 {
            result.append(cursor)
            // Adding one civil day preserves the time of day. After a midnight
            // DST gap that would carry 01:00 into every following day, breaking
            // startOfDay-based selection/scroll identities. Advance by the actual
            // day boundary instead (also handles short/long days and skipped dates).
            guard let next = calendar.dateInterval(of: .day, for: cursor)?.end,
                  next > cursor else { break }
            cursor = next
        }
        return result
    }

    static func monthLeadingSpaces(_ date: Date, calendar: Calendar) -> Int {
        guard let start = calendar.dateInterval(of: .month, for: date)?.start else { return 0 }
        return (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7
    }

    /// The grid uses wall time, not elapsed seconds since midnight. Round down
    /// to a quarter hour, advancing gaps and choosing the first repeated time.
    static func draftStart(day: Date, y: Double, hourHeight: Double, calendar: Calendar) -> Date? {
        guard hourHeight.isFinite, hourHeight > 0, y >= 0, y < hourHeight * 24 else { return nil }
        let quarter = Int(y / hourHeight * 4)
        guard let date = calendar.date(bySettingHour: quarter / 4, minute: quarter % 4 * 15,
                                       second: 0, of: day, matchingPolicy: .nextTime,
                                       repeatedTimePolicy: .first),
              calendar.isDate(date, inSameDayAs: day) else { return nil }
        return date
    }

    static func minuteOfDay(_ date: Date, calendar: Calendar) -> Double {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return Double((parts.hour ?? 0) * 60 + (parts.minute ?? 0)) + Double(parts.second ?? 0) / 60
    }

    static func placements(entries: [SchedulerGridEntry], day: Date, calendar: Calendar,
                           hourHeight: Double = 72, minimumHeight: Double = 44) -> [Placement] {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        let fullHeight = 24 * hourHeight
        var result = entries.filter { !$0.isAllDay && $0.intersects(interval) }.map { entry in
            let top = minuteOfDay(max(entry.start, interval.start), calendar: calendar) * hourHeight / 60
            let bottom = entry.end >= interval.end ? fullHeight
                : minuteOfDay(entry.end, calendar: calendar) * hourHeight / 60
            // Wall-clock hours align across the week. On a DST fold, a block may
            // end at an earlier displayed hour; the exact time/zone remains in its label.
            let height = max(minimumHeight, entry.isDeadline ? minimumHeight : bottom - top)
            return Placement(entry: entry, top: min(top, fullHeight - minimumHeight),
                             height: min(height, fullHeight - min(top, fullHeight - minimumHeight)),
                             lane: 0, laneCount: 1)
        }.sorted {
            if $0.top != $1.top { return $0.top < $1.top }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.id < $1.id
        }
        var groupStart = 0, groupEnd = -Double.infinity, laneEnds: [Double] = []
        func finishGroup(_ end: Int) {
            for index in groupStart..<end { result[index].laneCount = max(1, laneEnds.count) }
        }
        for index in result.indices {
            if result[index].top >= groupEnd {
                finishGroup(index); groupStart = index; laneEnds = []; groupEnd = -Double.infinity
            }
            let lane = laneEnds.firstIndex(where: { $0 <= result[index].top }) ?? laneEnds.count
            let end = result[index].top + result[index].height
            if lane == laneEnds.count { laneEnds.append(end) } else { laneEnds[lane] = end }
            result[index].lane = lane
            groupEnd = max(groupEnd, end)
        }
        finishGroup(result.count)
        return result
    }
}

/// A modal selection is consumed only after dismissal, and only if the rendered
/// occurrence still exists unchanged. The owning screen separately fences account/projection.
nonisolated struct SchedulerAllDaySelection {
    var day: Date?
    private(set) var pendingEntry: SchedulerGridEntry?
    private var scope: String?

    mutating func show(_ day: Date, scope: String) { pendingEntry = nil; self.day = day; self.scope = scope }
    mutating func select(_ entry: SchedulerGridEntry) {
        guard day != nil, pendingEntry == nil else { return }
        pendingEntry = entry
        day = nil
    }
    mutating func cancel() { pendingEntry = nil; day = nil; scope = nil }
    mutating func consume(in entries: [SchedulerGridEntry], scope: String) -> Int? {
        defer { pendingEntry = nil; self.scope = nil }
        guard day == nil, self.scope == scope, let pendingEntry, entries.contains(pendingEntry) else { return nil }
        return pendingEntry.id
    }
}
