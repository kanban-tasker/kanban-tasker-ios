import Foundation

/// Display-only names; server occurrence kinds and projection identities stay unchanged.
nonisolated enum SchedulerEntryPresentation {
    /// Keep labels in the same civil calendar as the projection and grid.
    /// Date.formatted() alone uses process defaults, not SwiftUI's environment.
    static func dateLabel(_ date: Date, style: Date.FormatStyle, calendar: Calendar) -> String {
        var displayStyle = style
        displayStyle.calendar = calendar
        displayStyle.timeZone = calendar.timeZone
        return date.formatted(displayStyle)
    }

    static func countLabel(_ count: Int) -> String {
        "\(count.formatted()) scheduled \(count == 1 ? "entry" : "entries")"
    }

    static func kindLabel(_ kind: String, isRecurring: Bool) -> String {
        let label: String
        switch kind {
        case "WorkBlock": label = "Work block"
        case "Due": label = "Due"
        default: label = "Scheduled task"
        }
        return isRecurring ? "\(label) · Repeats" : label
    }
}
