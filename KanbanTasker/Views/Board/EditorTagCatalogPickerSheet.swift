import SwiftUI

struct EditorTagCatalogPickerSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Binding var selectedTags: [String]
    @State private var query = ""
    @State private var scrollID: Int?
    @State private var fieldLimitMessage: String?
    private var owner: TaskEditorTagCatalogViewport { store.editorTagCatalogViewport }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if let fieldLimitMessage {
                        Text(fieldLimitMessage).foregroundStyle(.orange)
                            .accessibilityIdentifier("editor-tag-field-limit")
                    }
                    if let window = owner.picker.window {
                        Text("\(window.items.count) of \(window.totalCount) matching tags")
                            .font(.caption).foregroundStyle(.secondary)
                        if window.hasEarlier {
                            Button { Task { await owner.continuePicker(previous: true) } } label: {
                                Text("Previous tags").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        ForEach(window.items) { tag in
                            let token = owner.ownerIdentity
                            Button { toggle(tag, ownerIdentity: token) } label: {
                                HStack {
                                    TagChip(name: tag.name, color: ColorParser.resolvedColor(hex: tag.colorHex))
                                    Spacer()
                                    if !owner.selectedRawNames(for: tag.id).isEmpty { Image(systemName: "checkmark.circle.fill") }
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(tag.id)
                            .disabled(!owner.pickerSelectionIsCurrent || owner.hasLostAuthority)
                            .accessibilityLabel(owner.selectedRawNames(for: tag.id).isEmpty ? "Add \(tag.name)" : "Remove \(tag.name)")
                        }
                        if window.hasMore {
                            Button { Task { await owner.continuePicker(previous: false) } } label: {
                                Text("More tags").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        if window.isLoading { ProgressView("Loading tags") }
                        if !window.isLoading, window.items.isEmpty, window.errorMessage == nil {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                    if let message = owner.errorMessage {
                        Text(message).foregroundStyle(.secondary)
                        Button { Task { _ = await owner.loadPicker(query: query, force: true) } } label: {
                            Text("Refresh tags").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }.scrollTargetLayout().padding(24)
            }
            .scrollPosition(id: $scrollID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                guard let window = owner.picker.window else { return }
                let visible = Set(ids), rows = window.items
                let indices = rows.indices.filter { visible.contains(rows[$0].id) }
                window.visibleTaskID = indices.first.map { rows[$0].id }
                guard let first = indices.first, let last = indices.last else { return }
                Task {
                    if first < 10, window.hasEarlier { await owner.continuePicker(previous: true) }
                    else if last >= rows.count - 15, window.hasMore { await owner.continuePicker(previous: false) }
                }
            }
            .searchable(text: $query, prompt: "Search tags")
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Add from Catalog")
            .ktInlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button { dismiss() } label: { Text("Done").ktToolbarLabelTarget() }
            } }
            .task(id: Data(query.utf8)) { _ = await owner.loadPicker(query: query) }
            .onChange(of: selectedTags.map { Data($0.utf8) }) { fieldLimitMessage = nil }
        }.ktAdaptiveSheetSizing()
    }

    private func toggle(_ tag: TaskTag, ownerIdentity: UUID) {
        guard owner.pickerSelectionIsCurrent, owner.owns(ownerIdentity),
              owner.picker.window?.items.contains(where: { $0.id == tag.id }) == true else { return }
        let existing = owner.selectedRawNames(for: tag.id)
        if existing.isEmpty {
            guard let appended = EditorTagDraftNames.appending(tag.name, to: selectedTags) else {
                fieldLimitMessage = EditorTagDraftNames.fieldLimitMessage
                return
            }
            selectedTags = appended
        } else {
            selectedTags.removeAll { name in existing.contains(where: { EditorTagDraftNames.same($0, name) }) }
        }
        fieldLimitMessage = nil
    }
}
