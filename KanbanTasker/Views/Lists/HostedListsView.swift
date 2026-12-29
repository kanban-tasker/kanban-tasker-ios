import SwiftUI

struct HostedListsView: View {
    var usesExistingNavigation = false
    @Environment(WorkspaceStore.self) private var store
    @State private var viewport = HostedListsViewport()
    @State private var query = ""
    @State private var listQuery = ""
    @State private var showCompleted = false
    @State private var manual = false
    @State private var quickTitle = ""
    @State private var showLibrary = false
    @State private var showOptions = false
    @State private var reorderPresentation: HostedListReorderPresentation?
    @State private var editingList: TaskList?
    @State private var editingItem: TaskListItem?
    @State private var converting: TaskListItem?
    @State private var presentationOwner: UUID?
    @State private var presentationIdentity = UUID()
    @State private var scrollID: String?
    @State private var libraryScrollID: Int?

    private var identity: String {
        "\(store.configuration.apiBaseURL):\(store.authService.currentUser?.id ?? 0):\(store.authService.sessionGeneration):\(store.captureAccountOperationGeneration()):\(store.selectedWorkspaceId)"
    }
    private var itemQueryIdentity: String {
        "\(identity):\(viewport.selected?.id ?? 0):\(viewport.selectionIdentity):\(search):\(showCompleted):\(manual):\(store.tagMetadataRevision)"
    }

    var body: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if viewport.isContext(identity) {
                        switcher
                        if viewport.selected != nil {
                            quickAdd
                            itemHeader
                            ListItemFilterChips(query: $query, showCompleted: $showCompleted, manual: $manual)
                            itemResults
                        } else if viewport.isLoading || viewport.catalog.isLoading {
                            loadingLists
                        } else if viewport.errorMessage == nil && viewport.catalog.errorMessage == nil {
                            EmptyStateView(icon: "list.bullet.rectangle", title: "No lists in this workspace", message: "Create a list to start adding lightweight checklist items.")
                        }
                        failure
                    }
                }.scrollTargetLayout().padding(KTDesign.screenPadding).padding(.bottom, KTDesign.scrollBottomPadding)
            }
            .scrollPosition(id: $scrollID)
            .ktInteractiveKeyboardDismiss()
            .overlay {
                if !viewport.isContext(identity) { loadingLists }
            }
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("Lists").ktInlineNavigationTitle()
            .toolbar { ToolbarItemGroup(placement: .primaryAction) {
                KoraShortcutButton()
                Button("New list", systemImage: "plus") { presentationIdentity = UUID(); presentationOwner = viewport.owner; editingList = .blank }
            } }
        }
        .task(id: identity) {
            configure()
            await restoreCatalogSelection()
            await reloadItems()
        }
        .task(id: itemQueryIdentity) { await reloadItems() }
        .sheet(isPresented: $showLibrary) { library }
        .sheet(isPresented: $showOptions) { options }
        .sheet(item: $reorderPresentation) { presentation in
            HostedListReorderSheet(viewport: viewport, presentation: presentation, onClose: {
                Task { if presentation.isCurrent(in: viewport) { await refresh() } }
            })
        }
        .sheet(item: $editingList) { list in listEditor(list) }
        .sheet(item: $editingItem) { item in itemEditor(item) }
        .sheet(item: $converting) { item in conversionSheet(item) }
        .onChange(of: editingItem?.id) { old, new in
            if let old { viewport.pinDraft(old, active: false) }
            if let new { viewport.pinDraft(new, active: true) }
        }
        .onDisappear { viewport.close() }
    }

    private var loadingLists: some View {
        ProgressView("Loading lists")
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private func configure() {
        let captured = identity, account = store.captureAccountOperationGeneration(), workspace = store.selectedWorkspaceId
        viewport.configure(api: store.api, workspaceID: workspace, context: captured, ensureOwner: {
            try store.ensureAccountOperationIsCurrent(account)
            guard store.usesBoundedDiscoveryCatalogs, identity == captured, workspace == store.selectedWorkspaceId else { throw CancellationError() }
        }, acknowledge: { store.acknowledgeHostedListsMutation(account: account, workspaceID: workspace) })
    }
    private func reloadItems() async {
        await viewport.refreshItems(query: search, showCompleted: showCompleted, manual: manual,
                                    metadataRevision: store.tagMetadataRevision)
    }
    private func refresh() async {
        configure()
        await restoreCatalogSelection()
        await reloadItems()
    }
    private func restoreCatalogSelection() async {
        let context = identity
        let owner = viewport.owner
        let selectedID = store.selectedListId
        let search = listQuery
        let isCurrent = {
            identity == context && viewport.isContext(context) && viewport.owns(owner)
                && store.selectedListId == selectedID && listQuery == search
        }
        guard let restored = await viewport.loadCatalog(query: search, selectedID: selectedID, isCurrent: isCurrent),
              identity == context, viewport.isContext(context), viewport.owns(owner),
              viewport.catalog.query == search, store.selectedListId == selectedID,
              !viewport.catalog.hasLostAuthority,
              (restored == 0 ? viewport.selected == nil : viewport.selected?.id == restored) else { return }
        store.selectedListId = restored
    }
    private var switcher: some View {
        HStack {
            Button { showLibrary = true } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(viewport.selected?.name ?? "Choose List").font(.headline)
                    Text("\(store.selectedWorkspaceName) · \(viewport.openCount.map(String.init) ?? "—") open · \(viewport.completedCount.map(String.init) ?? "—") completed")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.buttonStyle(.plain)
            Menu {
                if let list = viewport.selected?.metadata {
                    Button("Edit list", systemImage: "pencil") { presentationIdentity = UUID(); presentationOwner = viewport.owner; editingList = list }
                    Button("Reorder items", systemImage: "arrow.up.arrow.down") {
                        reorderPresentation = HostedListReorderPresentation(viewport: viewport)
                    }
                }
                Button("New list", systemImage: "plus") { presentationIdentity = UUID(); presentationOwner = viewport.owner; editingList = .blank }
            } label: { Image(systemName: "ellipsis").frame(width: 48, height: 48) }
        }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius))
    }
    private var quickAdd: some View {
        HStack {
            TextField("Add to \(viewport.selected?.name ?? "list")", text: $quickTitle)
                .textFieldStyle(QuickEntryFieldStyle())
                .onSubmit { addQuickItem() }
            Button("Add", systemImage: "plus") { addQuickItem() }.frame(minWidth: 44, minHeight: 44)
                .disabled(quickTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewport.isWriting || viewport.requiresWriteReconciliation)
        }
    }
    private func addQuickItem() {
        guard let list = viewport.selected, !viewport.isWriting else { return }
        var item = TaskListItem.blank(listId: list.id); item.title = quickTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.title.isEmpty else { return }
        let owner = viewport.owner, submitted = quickTitle
        Task {
            guard viewport.owns(owner) else { return }
            let saved = await viewport.saveItem(item)
            guard viewport.owns(owner) else { return }
            if saved != nil, quickTitle.utf8.elementsEqual(submitted.utf8) { quickTitle = "" }
            if saved != nil { await refresh() }
        }
    }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasCurrentItems: Bool {
        viewport.matchesItems(query: search, showCompleted: showCompleted, manual: manual)
    }

    @ViewBuilder private var itemResults: some View {
        if hasCurrentItems, viewport.windows.values.contains(where: { $0.totalCount > 0 }) {
            sections
        } else if viewport.isLoading {
            ProgressView("Loading items").frame(maxWidth: .infinity)
        } else if hasCurrentItems, viewport.shownCount == 0, viewport.errorMessage == nil,
                  !viewport.requiresWriteReconciliation, let completed = viewport.completedCount {
            ListItemsEmptyState(query: $query, showCompleted: $showCompleted, completedCount: completed)
        }
    }

    private var itemHeader: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("Items").font(.title3.bold())
                Text("\(hasCurrentItems ? viewport.shownCount.map(String.init) ?? "—" : "—") shown")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(); Button("View", systemImage: "line.3.horizontal.decrease") { showOptions = true }.buttonStyle(.bordered)
        }
    }
    private var sections: some View {
        ForEach(manual ? [HostedListBucket.manual] : Array(HostedListBucket.allCases.dropLast()), id: \.self) { bucket in
            if let window = viewport.windows[bucket], window.totalCount > 0 { section(bucket, window: window) }
        }
    }
    private func section(_ bucket: HostedListBucket, window: AgendaListItemWindow) -> some View {
        let owner = viewport.owner
        return LazyVStack(alignment: .leading, spacing: 8) {
            HStack { Text(bucket.title).font(.headline); Spacer(); Text(viewport.shownCount == nil ? "—" : "\(window.totalCount)").font(.caption.bold()).foregroundStyle(.secondary) }
            if window.hasEarlier { pageButton("Previous items", bucket: bucket, forward: false, window: window) }
            ForEach(window.items) { item in
                ListItemRow(item: item, tagCatalog: [], onToggle: { mutate { await viewport.toggle(item) } },
                    onEdit: { presentationIdentity = UUID(); presentationOwner = viewport.owner; editingItem = item }, onArchive: { mutate { await viewport.deleteItem(item) } }, onConvert: { presentationIdentity = UUID(); presentationOwner = viewport.owner; converting = item })
                    .id("\(bucket.rawValue):\(item.id)")
                    .onScrollVisibilityChange(threshold: 0.01) { visible in
                        guard viewport.owns(owner), viewport.windows[bucket] === window else { return }
                        viewport.setVisible(bucket, id: item.id, visible: visible)
                        if visible { Task { await viewport.continueVisible(bucket, owner: owner, window: window) } }
                    }
                    .onDisappear {
                        guard viewport.owns(owner), viewport.windows[bucket] === window else { return }
                        viewport.setVisible(bucket, id: item.id, visible: false)
                    }
            }
            if window.hasMore { pageButton("More items", bucket: bucket, forward: true, window: window) }
            if window.isLoading { ProgressView("Loading items") }
        }.scrollTargetLayout()
        .onChange(of: window.restorationGeneration) { _, _ in
            guard viewport.owns(owner), viewport.windows[bucket] === window,
                  let current = scrollID, current.hasPrefix("\(bucket.rawValue):"),
                  let id = window.restorationID else { return }
            scrollID = "\(bucket.rawValue):\(id)"
        }
    }
    private func pageButton(_ title: String, bucket: HostedListBucket, forward: Bool, window: AgendaListItemWindow) -> some View {
        let owner = viewport.owner
        return Button { Task { await viewport.advance(bucket, forward: forward, owner: owner, window: window) } } label: { Text(title).frame(minWidth: 44, minHeight: 44) }
    }
    private func catalogPageButton(_ title: String, forward: Bool, window: AgendaItemWindow<HostedListSummary>) -> some View {
        let owner = viewport.owner
        return Button(title) { Task { await viewport.advanceCatalog(forward: forward, owner: owner, window: window) } }.frame(minHeight: 44)
    }
    private func mutate(_ action: @escaping () async -> Bool) {
        let owner = viewport.owner, intent = viewport.selectionIdentity
        Task {
            guard viewport.owns(owner), viewport.selectionIdentity == intent else { return }
            let accepted = await action()
            if accepted, viewport.owns(owner), viewport.selectionIdentity == intent {
                // Item receipts keep the current list selected. Its header and
                // buckets reconcile here; discovery reloads when the library opens.
                await reloadItems()
            }
        }
    }
    @ViewBuilder private var failure: some View {
        if let message = viewport.errorMessage ?? viewport.catalog.errorMessage {
            Text(message).foregroundStyle(.secondary)
            Button { Task { await refresh() } } label: { Text("Refresh").frame(minWidth: 44, minHeight: 44) }
        }
        if viewport.requiresWriteReconciliation {
            Text("A write outcome is unknown. Its original request will not be submitted again automatically.").font(.footnote).foregroundStyle(.secondary)
            Button { Task { if await viewport.reconcileConversion() { await refresh() } } } label: { Text("Check original conversion").frame(minHeight: 44) }
        }
    }
    private var library: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    WorkspacePickerRow(nameLineLimit: 2)
                    if viewport.isContext(identity), viewport.catalog.isLoading {
                        loadingLists
                    } else if viewport.isContext(identity), viewport.catalog.totalCount == 0,
                              !listQuery.isEmpty, viewport.catalog.errorMessage == nil {
                        ContentUnavailableView.search(text: listQuery)
                        Button("Clear search") { listQuery = "" }.frame(minHeight: 44)
                    }
                    if viewport.isContext(identity), let window = viewport.catalog.window, window.hasEarlier { catalogPageButton("Previous lists", forward: false, window: window) }
                    ForEach(viewport.isContext(identity) ? viewport.catalog.items : []) { list in
                        Button {
                            viewport.choose(list); store.selectedListId = list.id; showLibrary = false
                        } label: {
                            HStack { VStack(alignment: .leading) { Text(list.name); Text("\(list.openCount) open · \(list.completedItemCount) completed").font(.caption).foregroundStyle(.secondary) }; Spacer(); if viewport.selected?.id == list.id { Image(systemName: "checkmark.circle.fill") } }.frame(minHeight: 44)
                        }.buttonStyle(.plain).id(list.id)
                    }
                    if viewport.isContext(identity), let window = viewport.catalog.window, window.hasMore { catalogPageButton("More lists", forward: true, window: window) }
                    if viewport.isContext(identity) { failure } else { loadingLists }
                }.scrollTargetLayout().padding(KTDesign.screenPadding)
            }
            .scrollPosition(id: $libraryScrollID)
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
                guard viewport.isContext(identity), let window = viewport.catalog.window else { return }
                let owner = viewport.owner
                let visible = Set(ids), rows = window.items.filter { visible.contains($0.id) }
                window.pinnedTaskIDs = visible
                Task { await viewport.continueCatalogVisible(first: rows.first?.id, last: rows.last?.id, owner: owner, window: window) }
            }
            .searchable(text: $listQuery, prompt: "Search lists").navigationTitle("Choose List")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showLibrary = false } } }
            .task(id: "\(identity):\(listQuery)") { await viewport.loadCatalog(query: listQuery, selectedID: viewport.selected?.id) }
        }.ktAdaptiveSheetSizing()
    }
    private var options: some View {
        NavigationStack {
            Form {
                Section("Search") {
                    HStack(spacing: 8) {
                        TextField("Search items", text: $query)
                            .accessibilityLabel("Search items")
                        ItemSearchClearButton(isVisible: !query.isEmpty) { query = "" }
                    }
                }
                Section("View") { Toggle("Show completed", isOn: $showCompleted); Toggle("Manual order", isOn: $manual) }
                Section {
                    if let open = viewport.openCount, let today = viewport.todayCount, let completed = viewport.completedCount {
                        if AdaptiveListSummary.usesAdaptiveLayout {
                            AdaptiveListSummary(open: open, today: today, completed: completed)
                        } else {
                            HStack { MetricPill(title: "Open", value: open, systemImage: "circle", tint: .blue); MetricPill(title: "Today", value: today, systemImage: "calendar", tint: .green); MetricPill(title: "Done", value: completed, systemImage: "checkmark.circle", tint: .purple) }
                        }
                    } else { Text("Counts unavailable until this list is refreshed.").foregroundStyle(.secondary) }
                }
            }
            .ktListFormStyle()
            .navigationTitle("View options")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showOptions = false } } }
        }.ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
            minimumHeight: 340, idealHeight: 420, maximumHeight: 620)
        .ktListSheetPresentation()
    }
    private func listEditor(_ list: TaskList) -> some View {
        let owner = presentationOwner ?? UUID(), presentation = presentationIdentity
        return NavigationStack { ListEditorView(list: list, hostedSave: { submitted in
            guard viewport.owns(owner), presentationIdentity == presentation, editingList != nil else { return nil }
            let intent = viewport.selectionIdentity
            let saved = await viewport.saveList(submitted)
            if let saved, await viewport.selectSavedList(saved.id, owner: owner, intent: intent,
                isCurrent: { presentationIdentity == presentation && editingList != nil }) {
                store.selectedListId = saved.id
                await refresh()
            }
            return saved
        }, hostedArchive: { submitted in
            guard viewport.owns(owner), presentationIdentity == presentation, editingList != nil else { return false }
            let saved = await viewport.archiveList(submitted)
            if saved, viewport.owns(owner), presentationIdentity == presentation, editingList != nil { await refresh() }
            return saved
        }, isCurrent: { viewport.owns(owner) && presentationIdentity == presentation && editingList != nil }) }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
            minimumHeight: 300, idealHeight: 380, maximumHeight: 620)
        .ktListSheetPresentation()
    }
    private func itemEditor(_ item: TaskListItem) -> some View {
        let owner = presentationOwner ?? UUID(), presentation = presentationIdentity
        return NavigationStack { ListItemEditorView(item: item, hostedSave: { submitted in
            guard viewport.owns(owner), presentationIdentity == presentation, editingItem != nil else { return nil }
            let intent = viewport.selectionIdentity
            let saved = await viewport.saveItem(submitted)
            if saved != nil, viewport.owns(owner), viewport.selectionIdentity == intent,
               presentationIdentity == presentation, editingItem != nil { await refresh() }
            return saved
        }, isCurrent: { viewport.owns(owner) && presentationIdentity == presentation && editingItem != nil }) }
    }
    private func conversionSheet(_ item: TaskListItem) -> some View {
        let owner = presentationOwner ?? UUID(), presentation = presentationIdentity
        return HostedListConvertSheet(viewport: viewport, item: item, isCurrent: { viewport.owns(owner) && presentationIdentity == presentation && converting != nil })
    }
}

private struct HostedListConvertSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewport: HostedListsViewport
    let item: TaskListItem
    let isCurrent: () -> Bool
    @State private var picker: String?
    @State private var busy = false
    var body: some View {
        NavigationStack {
            Form {
                Button { picker = "boards" } label: { LabeledContent("Board", value: viewport.destination.boards.selected?.name ?? "Choose board") }.frame(minHeight: 44)
                Button { picker = "columns" } label: { LabeledContent("Column", value: viewport.destination.columns.selected?.columnName ?? "Choose column") }.frame(minHeight: 44)
                if let error = viewport.destination.errorMessage ?? viewport.errorMessage { Text(error).foregroundStyle(.secondary) }
                if viewport.destination.boards.selected != nil, viewport.destination.columns.window?.totalCount == 0 {
                    Text("The default column will be created only if this board still has no configured columns.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .ktInsetDesktopForm()
            .navigationTitle("Copy to Board")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Create Task") { convert() }.disabled(busy || (viewport.destination.columns.selected == nil && viewport.destination.columns.window?.totalCount != 0) || !isCurrent()) }
                }
        }.ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
            minimumHeight: 300, idealHeight: 380, maximumHeight: 560)
            .task { if isCurrent() { _ = await viewport.loadConversionDestination(item) } }
            .sheet(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } })) { destinationPicker }
    }
    @ViewBuilder private var destinationPicker: some View {
        let choices = viewport.destination
        if picker == "boards" {
            EditorCatalogPickerSheet(title: "Boards", choices: choices.boards, name: { $0.name }, selectedID: choices.boards.selected?.id,
                reload: { query, force in if isCurrent() { _ = await choices.loadBoards(query: query, selectedID: choices.boards.selected?.id, force: force) } },
                select: { board in
                    let owner = viewport.owner, intent = choices.boards.selectionIdentity
                    Task { _ = await viewport.loadConversionColumns(boardID: board.id, owner: owner, intent: intent, isCurrent: isCurrent) }
                },
                synchronizeFailures: { choices.synchronizeFailures() }, ownsSelection: isCurrent)
        } else {
            EditorCatalogPickerSheet(title: "Columns", choices: choices.columns, name: { $0.columnName }, selectedID: choices.columns.selected?.id,
                reload: { query, force in if isCurrent(), let board = choices.boards.selected { _ = await choices.loadColumns(boardID: board.id, name: choices.columns.selected?.columnName ?? "", query: query, force: force) } },
                select: { _ in }, synchronizeFailures: { choices.synchronizeFailures() }, ownsSelection: isCurrent)
        }
    }
    private func convert() {
        guard !busy, isCurrent() else { return }; busy = true
        Task { guard isCurrent() else { busy = false; return }; let result = await viewport.convert(item, isCurrent: isCurrent); if result != nil, isCurrent() { dismiss() }; busy = false }
    }
}
