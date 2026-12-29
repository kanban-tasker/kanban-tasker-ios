import SwiftUI

struct ListItemFilterChips: View {
    @Binding var query: String
    @Binding var showCompleted: Bool
    @Binding var manual: Bool

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty || showCompleted || manual {
            FlowLayout(spacing: 6, rowSpacing: 0, constrainToWidth: true) {
                if !search.isEmpty {
                    FilterChip(title: "Search: \(search)", systemImage: "magnifyingglass") { query = "" }
                }
                if manual {
                    FilterChip(title: "Manual order", systemImage: "arrow.up.arrow.down") { manual = false }
                }
                if showCompleted {
                    FilterChip(title: "Showing completed", systemImage: "checkmark.circle") { showCompleted = false }
                }
            }
        }
    }
}

struct ListItemsEmptyState: View {
    @Binding var query: String
    @Binding var showCompleted: Bool
    let completedCount: Int

    var body: some View {
        VStack(spacing: 8) {
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label("No matching items", systemImage: "magnifyingglass").font(.headline)
                Button("Clear search") { query = "" }
                    .frame(minHeight: 44)
            } else if !showCompleted && completedCount > 0 {
                Label("All caught up", systemImage: "checkmark.circle").font(.headline)
                Button("Show completed") { showCompleted = true }
                    .frame(minHeight: 44)
            } else {
                Label("No items yet", systemImage: "checklist").font(.headline)
                Text("Add your first item above.").foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}
