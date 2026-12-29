import Foundation

struct WhatsNewRelease: Identifiable, Equatable, Sendable {
    struct Highlight: Identifiable, Equatable, Sendable {
        let id: String
        let symbol: String
        let title: String
        let message: String
    }

    /// Stable announcement identity, independent of TestFlight build numbers.
    let id: String
    let version: String
    let showAutomatically: Bool
    let highlights: [Highlight]
}

enum WhatsNewCatalog {
    // Release control: write the highlights, choose a NEW stable id, and opt in
    // explicitly for a noteworthy release. Maintenance builds leave this false.
    static let current = WhatsNewRelease(
        id: "1.2.0-workflows",
        version: "1.2.0",
        showAutomatically: true,
        highlights: highlights
    )

    private static var highlights: [WhatsNewRelease.Highlight] {
        var items: [WhatsNewRelease.Highlight] = [
            .init(id: "scheduler", symbol: "calendar.badge.plus", title: "Add tasks from the Time Grid",
                  message: "Select an empty slot in Scheduler’s Day or Week view to fill in the date and time for a new task."),
            .init(id: "all-day", symbol: "calendar", title: "All-day tasks stay on the right day",
                  message: "Today, Calendar, and My Plate now agree on all-day due dates. Tasks without a due time become overdue the next day."),
            .init(id: "today", symbol: "sun.max", title: "Filter tasks on Today",
                  message: "Select a summary card like Overdue to filter your tasks. Select it again to clear the filter."),
            .init(id: "first-board", symbol: "rectangle.stack", title: "Create your first board",
                  message: "In a new workspace, you can create your first board right from Today."),
            .init(id: "tasks", symbol: "checklist", title: "More room for tasks",
                  message: "My Plate fits more tasks on screen. Dates and checklists are closer to the top of the task editor."),
            .init(id: "lists", symbol: "line.3.horizontal.decrease.circle", title: "See what’s filtering a list",
                  message: "Remove a filter or clear a search directly above your list items.")
        ]
        #if os(macOS)
        items.insert(.init(id: "mac-shortcuts", symbol: "keyboard", title: "Mac keyboard shortcuts",
                           message: "Press ⇧⌘N for a new task or ⌘F to search on Boards and My Plate. See the Go menu for page shortcuts."), at: 1)
        #endif
        return items
    }
}
