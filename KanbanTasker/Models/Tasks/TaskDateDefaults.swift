import Foundation

extension KanbanTask {
    /// Explicit action only. Preserve the selected day and avoid the API's reserved
    /// midnight UTC value when suggesting a time in a western time zone.
    nonisolated mutating func addDueTime(calendar: Calendar = .current) {
        guard hasDateOnlyDue, let day = displayDueDate(calendar: calendar) else { return }
        for hour in [17, 16] {
            guard let candidate = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day),
                  TaskDateDefaults.utcCalendar.startOfDay(for: candidate) != candidate else { continue }
            dueAt = candidate
            return
        }
    }
}

nonisolated enum TaskDateDefaults {
    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// Only used when explicitly enabling a deadline, never to rewrite a saved date.
    static func suggestedDueDate(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let target = now.addingTimeInterval(3600)
        let minuteStart = calendar.dateInterval(of: .minute, for: target)?.start ?? target
        let minute = calendar.component(.minute, from: target)
        var advance = (15 - minute % 15) % 15
        if advance == 0 && target > minuteStart { advance = 15 }
        return calendar.date(byAdding: .minute, value: advance, to: minuteStart) ?? target
    }
}
