import SwiftUI

/// A wrapping prompt label with a real, nonoverlapping touch target. The parent
/// button owns sending and entitlement checks; this view is presentation only.
struct KoraPromptSuggestionLabel: View {
    let suggestion: String
    let isCompact: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(isCompact ? .caption.weight(.semibold) : .body)
                .foregroundStyle(.blue)
            Text(suggestion)
                .font(isCompact ? .subheadline.weight(.semibold) : .body)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.up.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isCompact ? 10 : 12)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground,
                    in: RoundedRectangle(cornerRadius: isCompact ? 14 : 12, style: .continuous))
        .contentShape(Rectangle())
    }
}
