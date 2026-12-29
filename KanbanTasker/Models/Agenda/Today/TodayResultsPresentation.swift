import Foundation

/// Presentation only; loading, cached rows and retry admission stay owned by
/// HomeAgendaViewport. An absent summary is not itself a failed request.
struct TodayResultsPresentation: Equatable, Sendable {
    let hasSummary: Bool
    let isLoading: Bool
    let hasError: Bool

    var showsInitialLoading: Bool { !hasSummary && (!hasError || isLoading) }
    var showsRetry: Bool { hasError }
    var showsRefreshProgress: Bool { hasSummary && isLoading }

    // A confirmed empty board library can arrive before the all-workspace agenda.
    // The initial loader or retry state owns the entire results area until then.
    func awaitsFirstSummary(isSignedIn: Bool) -> Bool { isSignedIn && !hasSummary }

    static func remainingContentHeight(viewportHeight: CGFloat, headerHeight: CGFloat, spacing: CGFloat) -> CGFloat {
        max(0, viewportHeight - headerHeight - spacing)
    }

    static func retryDelay(until retryAt: Date?, now: Date) -> Int {
        guard let retryAt else { return 0 }
        return max(0, Int(ceil(retryAt.timeIntervalSince(now))))
    }
}
