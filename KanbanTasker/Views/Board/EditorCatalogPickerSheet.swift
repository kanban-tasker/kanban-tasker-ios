import SwiftUI

struct EditorCatalogPickerSheet<Item: Decodable & Identifiable & Sendable>: View where Item.ID == Int {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let choices: EditorCatalogChoices<Item>
    let name: (Item) -> String
    let selectedID: Int?
    let reload: (String, Bool) async -> Void
    let select: (Item) -> Void
    let synchronizeFailures: () -> Void
    let ownsSelection: () -> Bool
    @State private var query = ""
    @State private var scrollID: Int?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if let selected = choices.selected {
                        Text("Selected: \(name(selected))").font(.caption).foregroundStyle(.secondary)
                    }
                    if let window = choices.window {
                        if window.hasEarlier {
                            Button { Task { await window.loadPrevious(); synchronizeFailures() } } label: {
                                Text("Previous options").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        ForEach(window.items) { item in
                            Button {
                                guard ownsSelection() else { return }
                                choices.choose(item); select(item); dismiss()
                            } label: {
                                HStack {
                                    Text(name(item)).frame(maxWidth: .infinity, alignment: .leading)
                                    if selectedID == item.id { Image(systemName: "checkmark.circle.fill") }
                                }.padding(.vertical, 10).frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(item.id)
                        }
                        if window.hasMore {
                            Button { Task { await window.loadNext(); synchronizeFailures() } } label: {
                                Text("More options").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        if window.isLoading { ProgressView("Loading options") }
                        if !window.isLoading, window.items.isEmpty, window.errorMessage == nil {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                    if let message = choices.errorMessage ?? choices.window?.errorMessage {
                        Text(message).foregroundStyle(.secondary)
                        Button { Task { if ownsSelection() { await reload(query, true) } } } label: {
                            Text("Try again").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }.scrollTargetLayout().padding(24)
            }
            .scrollPosition(id: $scrollID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                guard ownsSelection(), let window = choices.window else { return }
                let visible = Set(ids), items = window.items
                let indices = items.indices.filter { visible.contains(items[$0].id) }
                window.visibleTaskID = indices.first.map { items[$0].id }
                guard let first = indices.first, let last = indices.last else { return }
                Task {
                    if first < 10, window.hasEarlier { await window.loadPrevious() }
                    else if last >= items.count - 15, window.hasMore { await window.loadNext() }
                    synchronizeFailures()
                }
            }
            .searchable(text: $query, prompt: "Search \(title.lowercased())")
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button { dismiss() } label: { Text("Done").ktToolbarLabelTarget() }
            } }
            .task(id: query) { if ownsSelection() { await reload(query, false) } }
        }.ktAdaptiveSheetSizing()
    }
}
