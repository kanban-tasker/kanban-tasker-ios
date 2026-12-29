import SwiftUI

struct ListsView: View {
    var usesExistingNavigation = false
    @Environment(WorkspaceStore.self) private var store
    @State private var listQuery = ""
    @State private var query = ""
    @State private var showCompleted = false
    @State private var groupMode: ListGroupMode = .due
    @State private var quickAddTitle = ""
    @State private var editingList: TaskList?
    @State private var editingItem: TaskListItem?
    @State private var reorderingTarget: ListReorderTarget?
    @State private var convertingItem: TaskListItem?
    @State private var isShowingListLibrary = false
    @State private var isShowingViewOptions = false
    @State private var isAddingQuickItem = false
    @FocusState private var focusedInput: ListsInputFocus?

    private var filteredLists: [TaskList] {
        let text = listQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return store.taskLists }
        return store.taskLists.filter {
            $0.name.localizedCaseInsensitiveContains(text) || ($0.notes ?? "").localizedCaseInsensitiveContains(text)
        }
    }
    private var selectedList: TaskList? { store.taskLists.first { $0.id == store.selectedListId } ?? store.taskLists.first }
    private var allSelectedItems: [TaskListItem] {
        guard let selectedList else { return [] }
        return store.listItemsByList[selectedList.id] ?? []
    }
    private var selectedItems: [TaskListItem] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return allSelectedItems
            .filter { showCompleted || !$0.isCompleted }
            .filter { item in
                search.isEmpty || item.title.localizedCaseInsensitiveContains(search)
                    || (item.notes ?? "").localizedCaseInsensitiveContains(search)
            }
    }

    var body: some View {
        if store.usesBoundedDiscoveryCatalogs { HostedListsView(usesExistingNavigation: usesExistingNavigation) }
        else { legacyBody }
    }

    private var legacyBody: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    destinationSwitcher(selectedList)
                        .padding(.horizontal, KTDesign.screenPadding)

                    if let selectedList {
                        quickAddRow(for: selectedList)
                            .padding(.horizontal, KTDesign.screenPadding)

                        itemFeed(for: selectedList)
                            .padding(.horizontal, KTDesign.screenPadding)
                    } else if store.isLoading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading lists...")
                                .foregroundStyle(.secondary)
                        }
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else {
                        noListsState
                            .padding(.horizontal, KTDesign.screenPadding)
                    }
                }
                .padding(.bottom, KTDesign.scrollBottomPadding)
            }
            .ktInteractiveKeyboardDismiss()
            .background(Color.ktGroupedBackground.ignoresSafeArea())
            .navigationTitle("Lists")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    KoraShortcutButton()
                    Button {
                        dismissKeyboard()
                        editingList = .blank
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("New list")
                }
            }
        }
        .sheet(item: $editingList) { list in
            NavigationStack {
                ListEditorView(list: list)
            }
            .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                minimumHeight: 300, idealHeight: 380, maximumHeight: 620)
            .ktListSheetPresentation()
        }
        .sheet(isPresented: $isShowingListLibrary) {
            NavigationStack {
                listLibrarySheet
            }
        }
        .sheet(isPresented: $isShowingViewOptions) {
            #if os(iOS)
            NavigationStack {
                viewOptionsSheet
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #else
            NavigationStack {
                viewOptionsSheet
            }
            .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                minimumHeight: 340, idealHeight: 460, maximumHeight: 620)
            .ktListSheetPresentation()
            #endif
        }
        .sheet(item: $editingItem) { item in
            NavigationStack {
                ListItemEditorView(item: item)
            }
        }
        .sheet(item: $reorderingTarget) { target in
            NavigationStack {
                ListItemReorderView(listId: target.listId)
            }
        }
        .sheet(item: $convertingItem) { item in
            NavigationStack {
                ListItemConvertView(item: item)
            }
        }
        .task {
            if store.taskLists.isEmpty {
                await store.refresh()
            }
        }
    }

    private func destinationSwitcher(_ list: TaskList?) -> some View {
        HStack(spacing: 0) {
            Button {
                dismissKeyboard()
                isShowingListLibrary = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: list.map { iconName($0.iconKey) } ?? "list.bullet")
                        .font(.headline)
                        .foregroundStyle(list.map { ColorParser.color(hex: $0.colorHex) } ?? Color.accentColor)
                        .frame(width: 40, height: 40)
                        .background((list.map { ColorParser.color(hex: $0.colorHex) } ?? Color.accentColor).opacity(0.14), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(list?.name ?? (store.isLoading ? "Loading lists..." : "No list selected"))
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(destinationMetadata(for: list))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(destinationAccessibilityLabel(for: list))

            Divider()
                .frame(height: 32)

            Menu {
                if let list {
                    Button("Edit list", systemImage: "pencil") {
                        editingList = list
                    }
                    if groupMode == .manual, allSelectedItems.filter({ !$0.isCompleted }).count > 1 {
                        Button("Reorder items", systemImage: "arrow.up.arrow.down") {
                            reorderingTarget = ListReorderTarget(listId: list.id)
                        }
                    }
                }
                Button("New list", systemImage: "plus") {
                    editingList = .blank
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("List actions")
        }
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.22), lineWidth: 1)
        }
    }

    private var listLibrarySheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                WorkspacePickerRow(nameLineLimit: 2)

                if store.isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading lists...")
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else if store.taskLists.isEmpty {
                    EmptyStateView(icon: "list.bullet.rectangle", title: "No lists yet", message: "Create a list for errands, launch prep, personal admin, or quick work that does not need a board.")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else if filteredLists.isEmpty {
                    Text("No lists match this search.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 10) {
                        ForEach(filteredLists) { list in
                            listLibraryRow(list)
                        }
                    }
                }
            }
            .padding(KTDesign.screenPadding)
        }
        .background(Color.ktGroupedBackground.ignoresSafeArea())
        .searchable(text: $listQuery, prompt: "Search lists")
        .navigationTitle("Choose List")
        .ktInlineNavigationTitle()
        .toolbar {
            ToolbarItemGroup(placement: .confirmationAction) {
                Button {
                    isShowingListLibrary = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        editingList = .blank
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New list")

                Button("Done") {
                    isShowingListLibrary = false
                }
            }
        }
    }

    private func listLibraryRow(_ list: TaskList) -> some View {
        HStack(spacing: 0) {
            Button {
                store.selectedListId = list.id
                isShowingListLibrary = false
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: iconName(list.iconKey))
                        .font(.headline)
                        .foregroundStyle(ColorParser.color(hex: list.colorHex))
                        .frame(width: 36, height: 36)
                        .background(ColorParser.color(hex: list.colorHex).opacity(0.14), in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        Text(list.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text("\(openCount(list.id)) open  ·  \(completedCount(list.id)) completed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if store.selectedListId == list.id {
                        Text("Current")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.green.opacity(0.14), in: Capsule())
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                Button("Edit list", systemImage: "pencil") {
                    isShowingListLibrary = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        editingList = list
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actions for \(list.name)")
        }
        .frame(maxWidth: .infinity)
        .background(store.selectedListId == list.id ? Color.accentColor.opacity(0.12) : Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(store.selectedListId == list.id ? Color.accentColor.opacity(0.32) : Color.secondary.opacity(0.14), lineWidth: 1)
        }
    }

    private func itemFeed(for list: TaskList) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Items")
                        .font(.title3.weight(.bold))
                    Text("\(selectedItems.count) shown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    dismissKeyboard()
                    isShowingViewOptions = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "line.3.horizontal.decrease")
                        Text("View")
                        if activeItemControlCount > 0 {
                            Text("\(activeItemControlCount)")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(minWidth: 20, minHeight: 20)
                                .background(Color.accentColor, in: Circle())
                        }
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(activeItemControlCount == 0 ? "View options" : "View options, \(activeItemControlCount) active")
            }

            ListItemFilterChips(query: $query, showCompleted: $showCompleted, manual: Binding(
                get: { groupMode == .manual }, set: { groupMode = $0 ? .manual : .due }))

            if groupedItems.allSatisfy({ $0.items.isEmpty }) {
                ListItemsEmptyState(query: $query, showCompleted: $showCompleted,
                                    completedCount: allSelectedItems.filter(\.isCompleted).count)
            } else {
                ForEach(groupedItems, id: \.title) { group in
                    if !group.items.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(group.title)
                                    .font(.headline)
                                Spacer()
                                Text("\(group.items.count)")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.ktSecondaryGroupedBackground, in: Capsule())
                            }
                            ForEach(group.items) { item in
                                ListItemRow(
                                    item: item,
                                    tagCatalog: store.tagCatalog,
                                    onToggle: { Task { await store.toggleListItem(item) } },
                                    onEdit: { editingItem = item },
                                    onArchive: { Task { await store.deleteListItem(item) } },
                                    onConvert: { convertingItem = item }
                                )
                                .simultaneousGesture(keyboardDismissTap)
                            }
                        }
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(keyboardDismissTap)
    }

    private func quickAddRow(for list: TaskList) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "plus.circle.fill")
                .foregroundStyle(.secondary)
            TextField("Add to \(list.name)", text: $quickAddTitle)
                .focused($focusedInput, equals: .quickAdd)
                .submitLabel(.done)
                .onSubmit { addQuickItem(to: list) }
            Button {
                addQuickItem(to: list)
            } label: {
                Image(systemName: "plus")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
            .disabled(quickAddTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingQuickItem)
            .accessibilityLabel("Add item")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.16), lineWidth: 1)
        }
    }

    private var viewOptionsSheet: some View {
        Form {
            Section("Search") {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search items", text: $query)
                        .focused($focusedInput, equals: .itemSearch)
                        .submitLabel(.done)
                        .onSubmit { dismissKeyboard() }
                    ItemSearchClearButton(isVisible: !query.isEmpty) { query = "" }
                }
            }

            Section("Group items") {
                Picker("Group", selection: $groupMode) {
                    ForEach(ListGroupMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section {
                Toggle("Show completed", isOn: $showCompleted)
            }

            Section("Summary") {
                listStats(items: allSelectedItems)
                    .padding(.vertical, 4)
            }

            if groupMode == .manual, let selectedList, allSelectedItems.filter({ !$0.isCompleted }).count > 1 {
                Section {
                    Button("Reorder items", systemImage: "arrow.up.arrow.down") {
                        dismissKeyboard()
                        isShowingViewOptions = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            reorderingTarget = ListReorderTarget(listId: selectedList.id)
                        }
                    }
                }
            }
        }
        .ktListFormStyle()
        .navigationTitle("View Options")
        .ktInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    dismissKeyboard()
                    isShowingViewOptions = false
                }
            }
        }
    }

    private var activeItemControlCount: Int {
        [!query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, showCompleted, groupMode != .due].filter { $0 }.count
    }

    private var groupedItems: [(title: String, items: [TaskListItem])] {
        let items = selectedItems.sorted { $0.sortOrder < $1.sortOrder }
        guard groupMode == .due else { return [("Manual order", items)] }
        let groups = Dictionary(grouping: items, by: dueGroup)
        let order = ["Past due", "Today", "Tomorrow", "Upcoming", "No due date", "Completed"]
        return order.map { title in (title, (groups[title] ?? []).sorted { $0.sortOrder < $1.sortOrder }) }
    }

    @ViewBuilder
    private func listStats(items: [TaskListItem]) -> some View {
        if AdaptiveListSummary.usesAdaptiveLayout {
            AdaptiveListSummary(open: items.filter { !$0.isCompleted }.count,
                today: items.filter { dueGroup($0) == "Today" }.count,
                completed: items.filter(\.isCompleted).count)
        } else {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                MetricPill(title: "Open", value: items.filter { !$0.isCompleted }.count, systemImage: "circle", tint: .blue)
                MetricPill(title: "Today", value: items.filter { dueGroup($0) == "Today" }.count, systemImage: "calendar", tint: .green)
                MetricPill(title: "Done", value: items.filter(\.isCompleted).count, systemImage: "checkmark.circle", tint: .purple)
            }
        }
    }

    private var noListsState: some View {
        VStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No lists in this workspace")
                .font(.headline)
            Text("Create a list to start adding lightweight checklist items.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Create List", systemImage: "plus") {
                editingList = .blank
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private func addQuickItem(to list: TaskList) {
        let title = quickAddTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !isAddingQuickItem else { return }
        quickAddTitle = ""
        focusedInput = nil
        var item = TaskListItem.blank(listId: list.id, sortOrder: (store.listItemsByList[list.id] ?? []).count)
        item.title = title
        isAddingQuickItem = true
        Task {
            await store.saveListItem(item)
            isAddingQuickItem = false
        }
    }

    private func openCount(_ listId: Int) -> Int {
        (store.listItemsByList[listId] ?? []).filter { !$0.isCompleted }.count
    }

    private func completedCount(_ listId: Int) -> Int {
        (store.listItemsByList[listId] ?? []).filter(\.isCompleted).count
    }

    private func destinationMetadata(for list: TaskList?) -> String {
        guard let list else { return store.selectedWorkspaceName }
        return "\(store.selectedWorkspaceName)  ·  \(openCount(list.id)) open  ·  \(completedCount(list.id)) completed"
    }

    private func destinationAccessibilityLabel(for list: TaskList?) -> String {
        guard let list else {
            return "Choose list. No list selected in \(store.selectedWorkspaceName)"
        }
        return "Choose list. Current list \(list.name) in \(store.selectedWorkspaceName)"
    }

    private func dueGroup(_ item: TaskListItem) -> String {
        if item.isCompleted { return "Completed" }
        guard let dueAt = item.dueAt else { return "No due date" }
        let calendar = Calendar.current
        if dueAt < calendar.startOfDay(for: Date()) { return "Past due" }
        if calendar.isDateInToday(dueAt) { return "Today" }
        if calendar.isDateInTomorrow(dueAt) { return "Tomorrow" }
        return "Upcoming"
    }

    private func iconName(_ key: String) -> String {
        key.contains(".") ? key : "list.bullet"
    }

    private var keyboardDismissTap: some Gesture {
        TapGesture().onEnded {
            dismissKeyboard()
        }
    }

    private func dismissKeyboard() {
        focusedInput = nil
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

/// Window width and text size decide whether summaries fit, independently of
/// the iPad's size class. Keep the compact iPhone's established grid unchanged.
struct AdaptiveListSummary: View {
    var open: Int
    var today: Int
    var completed: Int

    static var usesAdaptiveLayout: Bool {
        #if os(macOS)
        true
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                metrics
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(spacing: 8) {
                metrics
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var metrics: some View {
        MetricPill(title: "Open", value: open, systemImage: "circle", tint: .blue)
        MetricPill(title: "Today", value: today, systemImage: "calendar", tint: .green)
        MetricPill(title: "Done", value: completed, systemImage: "checkmark.circle", tint: .purple)
    }
}

extension View {
    @ViewBuilder
    func ktListSheetPresentation() -> some View {
        #if os(macOS)
        presentationSizing(.fitted)
        #else
        self
        #endif
    }

    /// Native desktop forms need grouped, inset content inside their bounded
    /// sheets. Keep the existing touch presentation unchanged on iPhone/iPad.
    @ViewBuilder
    func ktListFormStyle() -> some View {
        #if os(macOS)
        formStyle(.grouped)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        self
        #endif
    }
}

private enum ListsInputFocus: Hashable {
    case quickAdd
    case itemSearch
}

private enum ListGroupMode: String, CaseIterable, Identifiable {
    case due = "Due"
    case manual = "Manual"
    var id: String { rawValue }
}

struct ListItemRow: View {
    @Environment(WorkspaceStore.self) private var store
    var item: TaskListItem
    var tagCatalog: [TaskTag]
    var onToggle: () -> Void
    var onEdit: () -> Void
    var onArchive: () -> Void
    var onConvert: () -> Void
    @State private var confirmArchive = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(item.isCompleted ? .green : .secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
            .accessibilityLabel(item.isCompleted ? "Mark incomplete" : "Mark complete")

            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title.isEmpty ? "Untitled item" : item.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .strikethrough(item.isCompleted)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                    if let notes = item.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(notes)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    FlowLayout(spacing: 5) {
                        if let dueAt = item.dueAt {
                            Label(TaskDateGrouping.metadataDueText(dueAt), systemImage: "calendar")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.12), in: Capsule())
                        }
                        if item.recurrenceKind != "None" {
                            Label(item.recurrenceKind, systemImage: "repeat")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.purple.opacity(0.12), in: Capsule())
                        }
                        ForEach(item.tagList.prefix(3), id: \.self) { tag in
                            TagChip(name: tag, color: tagColor(tag))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Edit", systemImage: "pencil", action: onEdit)
                Button("Copy to board", systemImage: "rectangle.stack.badge.plus", action: onConvert)
                Button("Archive", systemImage: "archivebox", role: .destructive) {
                    confirmArchive = true
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .background(.thinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Item actions")
        }
        .padding(14)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.18), lineWidth: 1)
        }
        .modifier(VisibleTagMetadataRegistration(workspaceID: nil, names: Array(item.tagList.prefix(3)), hasInlineMetadata: item.tagDisplay != nil))
        .confirmationDialog("Archive list item?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive Item", role: .destructive, action: onArchive)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This hides the item from active list views.")
        }
    }

    private func tagColor(_ name: String) -> Color? {
        if let display = item.tagDisplay {
            return ColorParser.resolvedColor(hex: display.first { Data($0.rawName.utf8) == Data(name.utf8) }?.colorHex)
        }
        if store.usesBoundedDiscoveryCatalogs {
            return ColorParser.resolvedColor(hex: store.visibleTagMetadata.metadata(workspace: store.selectedWorkspaceId, rawName: name)?.colorHex)
        }
        let tag = tagCatalog.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return ColorParser.resolvedColor(hex: tag?.colorHex)
    }
}

struct ListEditorView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TaskList
    @State private var color: Color
    @State private var confirmArchive = false
    @State private var isSaving = false
    @State private var saveError: String?
    let hostedSave: ((TaskList) async -> TaskList?)?
    let hostedArchive: ((TaskList) async -> Bool)?
    let isCurrent: () -> Bool

    init(list: TaskList, hostedSave: ((TaskList) async -> TaskList?)? = nil,
         hostedArchive: ((TaskList) async -> Bool)? = nil, isCurrent: @escaping () -> Bool = { true }) {
        _draft = State(initialValue: list)
        _color = State(initialValue: ColorParser.color(hex: list.colorHex))
        self.hostedSave = hostedSave; self.hostedArchive = hostedArchive; self.isCurrent = isCurrent
    }

    var body: some View {
        Form {
            if let saveError { Text(saveError).foregroundStyle(.secondary) }
            Section("List") {
                TextField("Name", text: $draft.name)
                TextField("Notes", text: Binding(get: { draft.notes ?? "" }, set: { draft.notes = $0 }), axis: .vertical)
                ColorPicker("Color", selection: $color, supportsOpacity: false)
            }
            if draft.id > 0 {
                Section {
                    Button("Archive List", role: .destructive) {
                        confirmArchive = true
                    }
                }
            }
        }
        .ktListFormStyle()
        .navigationTitle(draft.id == 0 ? "New List" : "Edit List")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard !isSaving, isCurrent() else { return }
                    if hostedSave != nil { isSaving = true }
                    var submitted = draft; submitted.colorHex = ColorParser.hex(from: color) ?? draft.colorHex
                    Task {
                        guard isCurrent() else { isSaving = false; return }
                        if let hostedSave {
                            if let saved = await hostedSave(submitted) {
                                let unchanged = draft.id == submitted.id && draft.name == submitted.name && draft.notes == submitted.notes
                                    && (ColorParser.hex(from: color) ?? draft.colorHex) == submitted.colorHex
                                if draft.id == 0 { draft.id = saved.id }
                                if isCurrent(), unchanged { dismiss() }
                            } else if isCurrent() { saveError = "The save could not be confirmed. Review the list status before submitting again." }
                            isSaving = false; return
                        }
                        draft.colorHex = ColorParser.hex(from: color) ?? draft.colorHex
                        await store.saveList(draft)
                        dismiss()
                    }
                }
                .disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .confirmationDialog("Archive list?", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Archive List", role: .destructive) {
                guard !isSaving, isCurrent() else { return }
                if hostedArchive != nil { isSaving = true }
                let submitted = draft
                Task {
                    guard isCurrent() else { isSaving = false; return }
                    if let hostedArchive {
                        if await hostedArchive(submitted), isCurrent() { dismiss() }
                        isSaving = false; return
                    }
                    await store.deleteList(draft)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct ListItemEditorView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TaskListItem
    @State private var hasDueDate: Bool
    @State private var isSaving = false
    @State private var saveError: String?
    let hostedSave: ((TaskListItem) async -> TaskListItem?)?
    let isCurrent: () -> Bool

    init(item: TaskListItem, hostedSave: ((TaskListItem) async -> TaskListItem?)? = nil, isCurrent: @escaping () -> Bool = { true }) {
        _draft = State(initialValue: item)
        _hasDueDate = State(initialValue: item.dueAt != nil)
        self.hostedSave = hostedSave; self.isCurrent = isCurrent
    }

    var body: some View {
        Form {
            if let saveError { Text(saveError).foregroundStyle(.secondary) }
            Section("Item") {
                TextField("Title", text: $draft.title)
                TextField("Notes", text: Binding(get: { draft.notes ?? "" }, set: { draft.notes = $0 }), axis: .vertical)
                TextField("Tags", text: Binding(get: { draft.tags ?? "" }, set: { draft.tags = $0 }))
            }
            Section("Schedule") {
                Toggle("Due date", isOn: $hasDueDate)
                if hasDueDate {
                    DatePicker("Due", selection: Binding(get: { draft.dueAt ?? Date() }, set: { draft.dueAt = $0 }), displayedComponents: [.date, .hourAndMinute])
                }
                Picker("Repeats", selection: $draft.recurrenceKind) {
                    ForEach(["None", "Daily", "Weekly", "Monthly"], id: \.self) { Text($0).tag($0) }
                }
                if let label = RecurrenceIntervalPresentation.intervalLabel(kind: draft.recurrenceKind, interval: draft.recurrenceInterval) {
                    Stepper(label, value: $draft.recurrenceInterval, in: 1...365)
                }
            }
        }
        .ktInsetDesktopForm()
        .navigationTitle(draft.id == 0 ? "New Item" : "Edit Item")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard !isSaving, isCurrent() else { return }
                    if !hasDueDate { draft.dueAt = nil }
                    let submitted = draft
                    if hostedSave != nil { isSaving = true }
                    Task {
                        guard isCurrent() else { isSaving = false; return }
                        if let hostedSave {
                            if let saved = await hostedSave(submitted) {
                                let unchanged = draft == submitted
                                if draft.id == 0 { draft.id = saved.id }
                                if isCurrent(), unchanged { dismiss() }
                            } else if isCurrent() { saveError = "The save could not be confirmed. Review the item status before submitting again." }
                            isSaving = false; return
                        }
                        await store.saveListItem(draft)
                        dismiss()
                    }
                }
                .disabled(isSaving || draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 520, maximumWidth: 680,
                               minimumHeight: 420, idealHeight: 560, maximumHeight: 760)
    }
}

private struct ListItemReorderView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var listId: Int
    @State private var orderedItems: [TaskListItem] = []

    var body: some View {
        reorderList
        .navigationTitle("Reorder List")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            ListReorderActionDock(
                isDisabled: orderedItems.count < 2,
                onCancel: { dismiss() },
                onSave: {
                    Task {
                        await store.reorderListItems(listId: listId, orderedItems: orderedItems)
                        dismiss()
                    }
                }
            )
        }
        .onAppear {
            orderedItems = (store.listItemsByList[listId] ?? []).filter { !$0.isCompleted }.sorted { $0.sortOrder < $1.sortOrder }
        }
    }

    @ViewBuilder
    private var reorderList: some View {
        List {
            ForEach(orderedItems) { item in
                HStack {
                    Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(item.isCompleted ? .green : .secondary)
                    Text(item.title)
                        .lineLimit(2)
                    Spacer()
                    Image(systemName: "line.3.horizontal")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }
            .onMove { indices, offset in
                orderedItems.move(fromOffsets: indices, toOffset: offset)
            }
        }
        .safeAreaPadding(.bottom, 84)
        #if os(iOS)
        .environment(\.editMode, .constant(.active))
        #endif
    }
}

private struct ListReorderActionDock: View {
    var isDisabled: Bool
    var onCancel: () -> Void
    var onSave: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button("Cancel", action: onCancel)
                .buttonStyle(.bordered)
            Button(action: onSave) {
                Label("Save Order", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isDisabled)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(.separator.opacity(0.22), lineWidth: 1)
        }
        .padding(.horizontal, KTDesign.screenPadding)
        .padding(.bottom, 8)
    }
}

private struct ListItemConvertView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var item: TaskListItem
    @State private var boardId = 0
    @State private var columnName = ""

    var body: some View {
        Form {
            Section("Create task from item") {
                Picker("Board", selection: $boardId) {
                    ForEach(store.boards) { board in
                        Text(board.name).tag(board.id)
                    }
                }
                Picker("Column", selection: $columnName) {
                    ForEach(store.columns(for: boardId)) { column in
                        Text(column.columnName).tag(column.columnName)
                    }
                }
            }
        }
        .ktInsetDesktopForm()
        .navigationTitle("Copy to Board")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create Task") {
                    Task {
                        await store.convertListItemToTask(item, boardId: boardId, columnName: columnName.isEmpty ? nil : columnName)
                        dismiss()
                    }
                }
                .disabled(boardId == 0)
            }
        }
        .onAppear {
            boardId = store.selectedBoard?.id ?? store.boards.first?.id ?? 0
            columnName = store.columns(for: boardId).first?.columnName ?? ""
        }
        .onChange(of: boardId) {
            columnName = store.columns(for: boardId).first?.columnName ?? ""
        }
    }
}

private struct ListReorderTarget: Identifiable {
    let listId: Int
    var id: Int { listId }
}
