import SwiftUI

extension EnvironmentValues {
    @Entry var whatsNewPresentationOwner: UUID? = nil
}

struct WhatsNewSettingsButton: View {
    @Environment(WhatsNewStore.self) private var whatsNew
    @Environment(\.whatsNewPresentationOwner) private var owner

    var body: some View {
        Button {
            whatsNew.showFromSettings(owner: owner)
        } label: {
            Label("What’s New", systemImage: "sparkles")
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("settings-whats-new")
    }
}

struct WhatsNewPresentationHost: ViewModifier {
    @Environment(WhatsNewStore.self) private var whatsNew
    @Environment(\.whatsNewPresentationOwner) private var owner

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { whatsNew.presentationOwner == owner ? whatsNew.presentedRelease : nil },
            set: { if $0 == nil, whatsNew.presentationOwner == owner { whatsNew.dismiss() } }
        )) { release in
            WhatsNewView(release: release, onDone: { whatsNew.dismiss() })
        }
    }
}

struct WhatsNewView: View {
    let release: WhatsNewRelease
    let onDone: () -> Void
    @ScaledMetric(relativeTo: .title2) private var highlightIconSize = 32

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text("Version \(release.version)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(release.highlights) { highlight in
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: highlight.symbol)
                                .font(.title2)
                                .foregroundStyle(.tint)
                                .frame(width: highlightIconSize, height: highlightIconSize)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(highlight.title).font(.headline)
                                Text(highlight.message).foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if release.showsSourceCodeLink {
                        SourceCodeLink()
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("whats-new-source-code")
                    }
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Color.ktGroupedBackground)
            .navigationTitle("What’s New")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("whats-new-done")
                }
            }
        }
        .accessibilityIdentifier("whats-new-screen")
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 580, maxWidth: 720,
               minHeight: 420, idealHeight: 620, maxHeight: 850)
        #else
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #endif
    }
}

#Preview {
    WhatsNewView(release: WhatsNewCatalog.current, onDone: {})
}

#if DEBUG
/// Explicit, offline simulator preview. Does not bootstrap authentication,
/// Billing, or workspace data, and is absent from Release builds.
struct WhatsNewPreviewSettingsView: View {
    @State private var owner = UUID()
    var body: some View {
        NavigationStack {
            Form {
                Section("Feedback & updates") { WhatsNewSettingsButton() }
                Section {
                    Text("Offline preview. Open What’s New to see the current release notes.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings Preview")
        }
        .modifier(WhatsNewPresentationHost())
        .environment(\.whatsNewPresentationOwner, owner)
    }
}
#endif
