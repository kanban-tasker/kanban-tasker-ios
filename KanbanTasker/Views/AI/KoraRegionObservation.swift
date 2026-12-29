import SwiftUI

/// Scope availability to the visible feature, not the user's Billing entitlement.
struct KoraRegionObservation: ViewModifier {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var revision: UInt = 0
    let region: AiRegionalAvailabilityState

    func body(content: Content) -> some View {
        content
            .task {
                // NWPathMonitor delivers the initial path as well as later changes.
                for await _ in AiNetworkChanges.events() {
                    guard !Task.isCancelled else { return }
                    revision &+= 1
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { revision &+= 1 }
            }
            .task(id: [revision, store.accountSessionGeneration]) {
                guard revision != 0 else { return }
                await region.refresh(using: store)
            }
    }
}
