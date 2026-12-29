import SwiftUI

/// The badge stays content-sized; its transparent outer area supplies the
/// accessible touch target without inflating the painted capsule.
struct SelectedTagChip: View {
    var name: String
    var color: Color?
    var onRemove: () -> Void

    var body: some View {
        Button(action: onRemove) {
            HStack(spacing: 5) {
                Text(name).lineLimit(1).foregroundStyle(Color.primary)
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.secondary)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background((color ?? .clear).opacity(0.14), in: Capsule())
            .foregroundStyle(color ?? .primary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(nil, value: color)
        .accessibilityLabel("Remove tag \(name)")
    }
}
