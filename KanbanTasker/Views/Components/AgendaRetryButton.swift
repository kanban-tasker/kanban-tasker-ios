import SwiftUI

/// Only the control ticks. The viewport still owns request admission and retry policy.
struct AgendaRetryButton: View {
    let retryAt: Date?
    let isLoading: Bool
    let label: String
    let retry: () -> Void

    var body: some View {
        if let retryAt, retryAt > Date() {
            TimelineView(.explicit(Self.ticks(until: retryAt, from: Date()))) { context in
                control(delay: TodayResultsPresentation.retryDelay(until: retryAt, now: context.date))
            }
        } else {
            control(delay: 0)
        }
    }

    static func ticks(until deadline: Date, from now: Date) -> [Date] {
        let seconds = TodayResultsPresentation.retryDelay(until: deadline, now: now)
        return (0..<seconds).map { now.addingTimeInterval(Double($0)) } + [deadline]
    }

    private func control(delay: Int) -> some View {
        VStack(spacing: 6) {
            Button(action: retry) {
                Text("Try again").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(isLoading || delay > 0)
            .accessibilityLabel(label)
            if delay > 0 {
                Text("Retry available in \(delay)s")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
