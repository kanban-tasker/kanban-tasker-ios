#if os(macOS)
import SwiftUI

/// Selectable attributed Text keeps pointer links, but does not put its inline
/// links in AppKit's Tab order. Native actions offer the same validated routes
/// without replacing rich text, changing selection, or intercepting Tab globally.
struct KoraTaskReferenceActions: View {
    let references: [KoraTaskReference]
    let onOpenTaskLink: (URL) -> Void

    var body: some View {
        if references.count == 1, let reference = references.first {
            Button {
                onOpenTaskLink(reference.url)
            } label: {
                Label("Open task", systemImage: "arrow.up.forward.app")
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open task: \(reference.title)")
            .help(reference.title)
        } else if !references.isEmpty {
            Menu {
                ForEach(references) { reference in
                    Button(reference.title) { onOpenTaskLink(reference.url) }
                }
            } label: {
                Label("Open task", systemImage: "arrow.up.forward.app")
                    .frame(minHeight: 44)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Open task, \(references.count) results")
        }
    }
}
#endif
