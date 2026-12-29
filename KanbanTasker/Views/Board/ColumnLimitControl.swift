import SwiftUI

/// Shared by new-column and single-column editors. Each native control reserves
/// its own row so the switch and stepper do not visually crowd one another.
struct ColumnLimitControl: View {
    @Binding var hasTaskLimit: Bool
    @Binding var limit: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Limit tasks", isOn: $hasTaskLimit)
            .frame(minHeight: 44)

            if hasTaskLimit {
                Stepper("Maximum tasks: \(limit)", value: $limit, in: 1...99)
                    .frame(minHeight: 44)
            }
        }
    }
}
