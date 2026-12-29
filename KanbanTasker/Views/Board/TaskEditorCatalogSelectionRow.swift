import SwiftUI

/// Keep catalog loading presentation separate from selection/authority ownership.
struct TaskEditorCatalogSelectionRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    let value: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).foregroundStyle(.primary)
                        Text(value).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 8)
                    Text(value)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .help("Choose \(title.lowercased())")
    }
}

struct TaskEditorCatalogSectionHeader: View {
    let isLoading: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text("Board & Priority")
            Spacer(minLength: 8)
            Group {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Color.clear
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel("Board & Priority")
        .accessibilityValue(isLoading ? "Loading workspace options" : "")
    }
}
