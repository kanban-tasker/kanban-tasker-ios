import SwiftUI

private struct EditorTagEditRoute: Identifiable {
    let id = UUID()
    let title: String
}

/// Hosted editors use this independent catalog owner. Local/demo editors and
/// the standalone workspace catalog keep their original presentation and state.
struct EditorTagsCatalogView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var scrollID: Int?
    @State private var editRoute: EditorTagEditRoute?
    private var owner: TaskEditorTagCatalogViewport { store.editorTagCatalogViewport }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if let selected = owner.editor.selected {
                        Text("Selected: \(selected.name)").font(.caption).foregroundStyle(.secondary)
                    }
                    if let window = owner.catalog.window {
                        Text("\(window.items.count) of \(window.totalCount) matching tags")
                            .font(.caption).foregroundStyle(.secondary)
                        if window.hasEarlier {
                            Button { queueCatalogNavigation(window, previous: true) } label: {
                                Text("Previous tags").frame(minWidth: 44, minHeight: 44)
                            }
                        }
                        ForEach(window.items) { tag in
                            let token = owner.ownerIdentity
                            Button {
                                guard owner.owns(token), owner.catalog.window === window,
                                      window.items.contains(where: { $0.id == tag.id }) else { return }
                                owner.selectForEditing(tag); editRoute = EditorTagEditRoute(title: "Edit Tag")
                            } label: {
                                HStack {
                                    TagChip(name: tag.name, color: ColorParser.resolvedColor(hex: tag.colorHex))
                                    Spacer()
                                    if owner.editor.tagID == tag.id { Image(systemName: "checkmark.circle.fill") }
                                    Image(systemName: "pencil")
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(tag.id)
                            .accessibilityLabel("Edit \(tag.name), color \(tag.colorHex)")
                        }
                        if window.hasMore {
                            Button { queueCatalogNavigation(window, previous: false) } label: {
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
                        Button { refreshCatalog() } label: {
                            Text("Refresh tags").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }.scrollTargetLayout().padding(24)
            }
            .background(Color.ktGroupedBackground)
            .scrollPosition(id: $scrollID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01, updateVisibility)
            .searchable(text: $query, prompt: "Search Tags")
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Tags")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        owner.selectForEditing(nil); editRoute = EditorTagEditRoute(title: "Create Tag")
                    } label: { Label("New Tag", systemImage: "plus").ktToolbarLabelTarget() }
                    .disabled(!owner.canWrite)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Text("Done").ktToolbarLabelTarget() }
                }
            }
            .sheet(item: $editRoute) { route in
                EditorTagDraftSheet(title: route.title, draft: owner.editor, owner: owner) { _ in }
            }
            .task(id: Data(query.utf8)) { _ = await owner.loadCatalog(query: query) }
        }.ktAdaptiveSheetSizing()
    }

    private func updateVisibility(_ ids: [Int]) {
        guard let window = owner.catalog.window else { return }
        let visible = Set(ids), rows = window.items
        let indices = rows.indices.filter { visible.contains(rows[$0].id) }
        window.visibleTaskID = indices.first.map { rows[$0].id }
        guard let first = indices.first, let last = indices.last else { return }
        let identity = owner.ownerIdentity, visibleID = window.visibleTaskID
        Task {
            guard owner.owns(identity), owner.catalog.window === window,
                  window.visibleTaskID == visibleID else { return }
            if first < 10, window.hasEarlier { await owner.continueCatalog(previous: true) }
            else if last >= rows.count - 15, window.hasMore { await owner.continueCatalog(previous: false) }
        }
    }

    private func queueCatalogNavigation(_ window: AgendaItemWindow<TaskTag>, previous: Bool) {
        let identity = owner.ownerIdentity
        Task {
            guard owner.owns(identity), owner.catalog.window === window else { return }
            await owner.continueCatalog(previous: previous)
        }
    }

    private func refreshCatalog() {
        let identity = owner.ownerIdentity, context = owner.contextIdentity
        let selection = owner.editor.selectionIdentity
        Task { @MainActor in
            guard owner.ownerIdentity == identity, owner.contextIdentity == context,
                  owner.editor.selectionIdentity == selection,
                  await store.retryTaskEditorWorkspaceMetadata(),
                  owner.contextIdentity == context, owner.owns(owner.ownerIdentity),
                  owner.editor.selectionIdentity == selection else { return }
            _ = await owner.reconcileDraftWrite(owner.editor)
        }
    }
}

struct EditorCreateTaskTagSheet: View {
    @Environment(WorkspaceStore.self) private var store
    let onCreate: (TaskTag) -> Void
    @State private var draft = EditorTagEditDraft()

    var body: some View {
        EditorTagDraftSheet(title: "Create Tag", draft: draft, owner: store.editorTagCatalogViewport, onSaved: onCreate)
    }
}

struct EditorTagDraftSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let title: String
    let draft: EditorTagEditDraft
    let owner: TaskEditorTagCatalogViewport
    var retry: (@MainActor () async -> UUID?)? = nil
    let onSaved: (TaskTag) -> Void
    @State private var customColor = ColorParser.color(hex: "#0C66E4")
    @State private var nameFrame = CGRect.null
    @State private var confirmsDelete = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Tag") {
                    TagEditorFields(name: Binding(get: { draft.name }, set: draft.updateName),
                        colorHex: Binding(get: { draft.colorHex }, set: draft.updateColor), customColor: $customColor,
                        isNameFocused: $nameFocused, onNameFrameChange: { nameFrame = $0 }, onSubmit: { nameFocused = false })
                }
                if draft.tagID > 0 {
                    Section {
                        Button(role: .destructive) { confirmsDelete = true } label: {
                            Label("Delete tag", systemImage: "trash").frame(minHeight: 44)
                        }.disabled(!owner.canWrite || !draft.canSave(in: owner.contextIdentity))
                    }
                }
                if let message = draft.writeAdmissionMessage(in: owner.contextIdentity) ?? owner.errorMessage {
                    Section {
                        Text(message).foregroundStyle(.secondary)
                        Button {
                            let identity = owner.ownerIdentity, context = owner.contextIdentity
                            let selection = draft.selectionIdentity
                            Task { @MainActor in
                                guard owner.ownerIdentity == identity, owner.contextIdentity == context,
                                      draft.selectionIdentity == selection else { return }
                                let refreshedOwner: UUID
                                if let retry {
                                    guard let accepted = await retry() else { return }
                                    refreshedOwner = accepted
                                } else {
                                    guard await store.retryTaskEditorWorkspaceMetadata(),
                                          owner.contextIdentity == context else { return }
                                    refreshedOwner = owner.ownerIdentity
                                }
                                guard owner.owns(refreshedOwner), owner.contextIdentity == context,
                                      draft.selectionIdentity == selection else { return }
                                _ = await owner.reconcileDraftWrite(draft)
                            }
                        } label: {
                            Text("Refresh workspace options").frame(minWidth: 44, minHeight: 44)
                        }.disabled(owner.isWriting)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .background(TagKeyboardDismissInstaller(isEnabled: nameFocused, protectedFrame: nameFrame) { nameFocused = false })
            #endif
            .navigationTitle(title).ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { nameFocused = false; dismiss() } label: {
                        #if os(macOS)
                        Text("Cancel")
                        #else
                        Text("Cancel").frame(minWidth: 44, minHeight: 44)
                        #endif
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: {
                        #if os(macOS)
                        Text("Save")
                        #else
                        Text("Save").frame(minWidth: 44, minHeight: 44)
                        #endif
                    }
                        .disabled(!owner.canWrite || !draft.canSave(in: owner.contextIdentity)
                            || draft.request.name.isEmpty || draft.tagID > 0 && !draft.isDirty)
                }
            }
            .confirmationDialog("Delete tag?", isPresented: $confirmsDelete) {
                Button("Delete \(draft.name)", role: .destructive) { remove() }
                Button("Cancel", role: .cancel) { }
            } message: { Text("This tag will be removed from every task that uses it. This can’t be undone.") }
            .task { customColor = ColorParser.color(hex: draft.colorHex) }
            .onChange(of: draft.colorHex) { _, value in customColor = ColorParser.color(hex: value) }
        }
        #if os(macOS)
        .ktAdaptiveSheetSizing(minimumWidth: 480, idealWidth: 560, maximumWidth: 680,
            minimumHeight: 400, idealHeight: 480, maximumHeight: 680)
        .presentationSizing(.fitted)
        #else
        .ktAdaptiveSheetSizing()
        #endif
    }

    private func save() {
        let identity = owner.ownerIdentity, intent = draft.intentIdentity, selection = draft.selectionIdentity
        nameFocused = false
        Task {
            guard owner.owns(identity), draft.canSave(in: owner.contextIdentity), draft.intentIdentity == intent,
                  draft.selectionIdentity == selection else { return }
            guard let saved = await owner.saveDraft(draft), owner.owns(identity),
                  draft.intentIdentity == intent, draft.selectionIdentity == selection else { return }
            onSaved(saved); dismiss()
        }
    }

    private func remove() {
        let identity = owner.ownerIdentity, intent = draft.intentIdentity, selection = draft.selectionIdentity
        nameFocused = false
        Task {
            guard owner.owns(identity), draft.canSave(in: owner.contextIdentity), draft.intentIdentity == intent,
                  draft.selectionIdentity == selection else { return }
            guard await owner.delete(draft), owner.owns(identity), draft.deletionReceiptIdentity == intent else { return }
            dismiss()
        }
    }
}
