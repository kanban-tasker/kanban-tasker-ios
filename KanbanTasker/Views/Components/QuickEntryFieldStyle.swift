import SwiftUI

/// A bounded input surface for inline entry outside a native Form.
/// Focus, submission and validation remain owned by the calling view.
struct QuickEntryFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(.separator.opacity(0.2), lineWidth: 1)
            }
    }
}
