import SwiftUI

/// Settings never sends a prompt. Both entry points use the same disclosure.
struct KoraSharingSettingsRow: View {
    let permission: KoraSharingPermission
    @Environment(WorkspaceStore.self) private var store
    @State private var isPresented = false

    var body: some View {
        Button("Kora data sharing") { isPresented = true }
            .frame(minHeight: 44)
            .sheet(isPresented: $isPresented) {
                KoraSharingSheet(permission: permission, allowTitle: "Allow sharing") {
                    guard KoraSharingPermission(store: store) == permission else { return }
                    permission.setAllowed(true)
                }
            }
    }
}

struct KoraSharingSheet: View {
    let permission: KoraSharingPermission
    let allowTitle: LocalizedStringKey
    let allow: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(WorkspaceStore.self) private var store
    @AppStorage private var allowed: Bool

    init(permission: KoraSharingPermission, allowTitle: LocalizedStringKey, allow: @escaping () -> Void) {
        self.permission = permission
        self.allowTitle = allowTitle
        self.allow = allow
        _allowed = AppStorage(wrappedValue: false, permission.id)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("What Kora shares") {
                    Text("To answer you, Kanban sends your message, relevant chat history, and context from your selected board or workspace to OpenAI. This can include task titles, tags, due dates, and recent activity with author names.")
                    Text("Kanban saves chats so you can return to them. You can delete chat history in Kora, and turn off sharing in Settings. Other Kanban features don’t need this permission.")
                    if let privacy = ManagedServiceLinks.current?.privacy ?? OperatorServiceLinks.current.privacy {
                        Link("Privacy Policy", destination: privacy)
                            .frame(minHeight: 44)
                    } else {
                        Text("Ask your server operator about their privacy policy before sharing data.")
                    }
                }
                Section {
                    if allowed {
                        Button("Turn off sharing") {
                            guard KoraSharingPermission(store: store) == permission else { return }
                            permission.setAllowed(false)
                            dismiss()
                        }
                    } else {
                        Button(allowTitle) {
                            guard KoraSharingPermission(store: store) == permission else { return }
                            allow()
                            dismiss()
                        }
                    }
                } footer: {
                    Text("Your choice applies to this Kanban account on this device.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Kora data sharing")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(allowed ? "Close" : "Not now") { dismiss() }
                }
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 420, idealWidth: 500, maximumWidth: 600,
                               minimumHeight: 400, idealHeight: 470, maximumHeight: 640)
    }
}
