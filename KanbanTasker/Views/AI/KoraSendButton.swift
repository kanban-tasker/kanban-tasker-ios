import SwiftUI

struct KoraSendButton: View {
    var isBusy: Bool
    var canSend: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                }
            }
            .frame(width: 36, height: 36)
            .background(canSend ? Color.accentColor : Color.secondary.opacity(0.16), in: Circle())
            .foregroundStyle(canSend ? .white : .secondary)
            .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .accessibilityLabel(isBusy ? "Sending" : "Send message")
        .help(isBusy ? "Sending message" : "Send message")
    }
}
