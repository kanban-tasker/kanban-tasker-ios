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
    var showsSourceCodeLink = false
}

enum WhatsNewCatalog {
    // Release control: write the highlights, choose a NEW stable id, and opt in
    // explicitly for a noteworthy release. Maintenance builds leave this false.
    static let current = WhatsNewRelease(
        id: "1.3.0-open-source",
        version: "1.3.0",
        showAutomatically: true,
        highlights: [
            .init(id: "open-source", symbol: "chevron.left.forwardslash.chevron.right",
                  title: "Kanban Tasker is open source",
                  message: "You can now explore the code for iPhone, iPad, Mac and Apple Watch on GitHub."),
            .init(id: "contribute", symbol: "person.2",
                  title: "Help improve the app",
                  message: "Report a bug, suggest a feature or contribute a change. The contribution guide explains how to get started."),
            .init(id: "settings", symbol: "gearshape",
                  title: "Find the code anytime",
                  message: "Open Settings → About and choose View source code on GitHub.")
        ],
        showsSourceCodeLink: true
    )
}
