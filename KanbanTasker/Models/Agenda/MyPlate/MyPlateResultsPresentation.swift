import Foundation

struct MyPlateResultsPresentation: Equatable, Sendable {
    let hasSummary: Bool
    let isLoading: Bool
    let hasError: Bool

    var showsInitialLoading: Bool { !hasSummary && (!hasError || isLoading) }
    var showsRefreshProgress: Bool { hasSummary && isLoading }
    var showsRetry: Bool { hasError }
    var pendingCountsText: String { showsInitialLoading ? "Loading tasks…" : "Task counts unavailable" }

    func subtitle(matching: Int, total: Int) -> String {
        hasSummary ? "\(matching) visible of \(total) tasks" : pendingCountsText
    }

    func shownText(matching: Int) -> String {
        hasSummary ? "\(matching) shown" : (showsInitialLoading ? "Loading…" : "Unavailable")
    }

    static func remainingContentHeight(viewportHeight: CGFloat, headerHeight: CGFloat) -> CGFloat {
        max(0, viewportHeight - headerHeight - 14)
    }
}
