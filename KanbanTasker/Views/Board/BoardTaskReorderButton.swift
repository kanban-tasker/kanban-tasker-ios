import SwiftUI

/// Make the compact board's ordering fallback discoverable without changing
/// the reorder route, authorization, or backend neighbor-ordering contract.
struct BoardTaskReorderButton: View {
    var columnName: String
    var isEnabled: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Reorder", systemImage: "arrow.up.arrow.down")
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.ktSecondaryGroupedBackground, in: Capsule())
                .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel("Reorder \(columnName)")
        .help("Change task order in \(columnName)")
    }
}
