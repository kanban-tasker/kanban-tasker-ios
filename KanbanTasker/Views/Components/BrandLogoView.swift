import SwiftUI

struct BrandLogoView: View {
    var size: CGFloat = 44
    var showsShadow = false

    var body: some View {
        Image("KanbanTaskerLogo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(showsShadow ? 0.18 : 0), radius: showsShadow ? 14 : 0, y: showsShadow ? 8 : 0)
            .accessibilityLabel("Kanban Tasker")
    }
}
