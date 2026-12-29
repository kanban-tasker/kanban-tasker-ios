import SwiftUI

extension View {
    /// Native Mac toolbar buttons provide their own control sizing. Adding a
    /// touch-sized frame inside their label also enlarges the native bezel.
    @ViewBuilder
    func ktToolbarLabelTarget() -> some View {
        #if os(macOS)
        self
        #else
        frame(minWidth: 44, minHeight: 44)
        #endif
    }

    /// Apply inside a button label, after its compact visual treatment. Reserve
    /// actual layout space so neighboring targets cannot overlap.
    func ktMinimumInteractionTarget() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
