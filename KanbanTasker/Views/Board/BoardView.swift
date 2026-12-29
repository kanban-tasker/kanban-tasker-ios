import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct BoardView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var query = ""
    @State private var boardEditorRoute: BoardEditorRoute?
    @State private var firstVisibleBoardID: Int?
    @State private var visibleBoardIDs: Set<Int> = []
    @State private var boardDestinationID: Int?
    @State private var openingBoardID: Int?
    @State private var openingBoardReadID = UUID()
    @State private var openingBoardTask: Task<Void, Never>?
    @FocusState private var isBoardSearchFocused: Bool
    private let onOpenBoard: ((Int) -> Void)?

    init(onOpenBoard: ((Int) -> Void)? = nil) {
        self.onOpenBoard = onOpenBoard
    }

    private var filteredBoards: [Board] {
        if store.usesBoundedDiscoveryCatalogs { return store.boardDiscovery.items.compactMap(\.metadata) }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.boards.filter { board in
            search.isEmpty ||
            board.name.lowercased().contains(search) ||
            (board.notes ?? "").lowercased().contains(search) ||
            (board.description ?? "").lowercased().contains(search)
        }
    }

    var body: some View {
        Group {
            if onOpenBoard == nil {
                NavigationStack {
                    boardLibrary
                        .navigationDestination(item: $boardDestinationID) { BoardDetailView(boardId: $0) }
                }
            } else {
                boardLibrary
            }
        }
        #if os(macOS)
        .focusedSceneValue(\.focusWorkspaceSearch, PageSearchCommand(
            route: .init(page: .boards), focus: $isBoardSearchFocused))
        #endif
    }

    private var boardLibrary: some View {
        ScrollViewReader { proxy in
            boardLibraryContent
                .onChange(of: store.boardDiscovery.window?.restorationGeneration) { _, _ in
                    guard let window = store.boardDiscovery.window, let replacement = window.restorationID,
                          Self.needsReplacementAnchor(firstVisibleBoardID, in: window.items) else { return }
                    proxy.scrollTo(replacement, anchor: .top)
                }
        }
    }

    private var boardLibraryContent: some View {
        let boards = filteredBoards
        let state = libraryState(hasRows: !boards.isEmpty)
        return ScrollView {
            VStack(spacing: 18) {
                ScreenHeader(title: "Boards", subtitle: boardCountLabel) {
                    HStack(spacing: 10) {
                        KoraShortcutButton()
                        HeaderAddButton(title: "Add board") {
                            dismissBoardSearchKeyboard()
                            boardEditorRoute = BoardEditorRoute.create(in: store)
                        }
                    }
                }
                .simultaneousGesture(boardSearchDismissTap)

                WorkspaceContextBar()
                    .simultaneousGesture(boardSearchDismissTap)

                searchField
                    .padding(.horizontal, KTDesign.screenPadding)
                    .anchorPreference(key: BoardLoadingHeaderBounds.self, value: .bounds) {
                        state == .loading ? $0 : nil
                    }

                switch state {
                case .loading:
                    EmptyView() // The indicator is centered in the viewport below search.
                case .failed(let message):
                    catalogWarning(message)
                case .noWorkspace:
                    EmptyStateView(icon: "rectangle.3.group", title: "Choose a workspace",
                                   message: "Select a workspace to see its boards.")
                        .frame(minHeight: 360)
                case .empty, .noMatches:
                    EmptyStateView(
                        icon: "rectangle.3.group",
                        title: state == .empty ? "Create your first board" : "No matching boards",
                        message: state == .empty ? "Boards hold columns, tasks, dates, tags, and checklists." : "Try a different search."
                    )
                    .frame(minHeight: 360)
                    .contentShape(Rectangle())
                    .simultaneousGesture(boardSearchDismissTap)
                case .rows:
                    if store.usesBoundedDiscoveryCatalogs, let message = store.boardDiscovery.errorMessage {
                        catalogWarning(message)
                    }
                    LazyVStack(spacing: 12) {
                        if store.usesBoundedDiscoveryCatalogs, store.boardDiscovery.window?.hasEarlier == true {
                            Button("Previous boards") { Task { await store.boardDiscovery.previous() } }
                                .frame(minHeight: 44).disabled(store.boardDiscovery.isLoading)
                        }
                        ForEach(boards) { board in
                            boardLink(for: board)
                                .id(board.id)
                                .buttonStyle(.plain)
                                .simultaneousGesture(boardSearchDismissTap)
                                .contextMenu {
                                    Button("Edit", systemImage: "pencil") {
                                        dismissBoardSearchKeyboard()
                                        presentEditor(board)
                                    }
                                    Button("Delete", systemImage: "trash", role: .destructive) {
                                        dismissBoardSearchKeyboard()
                                        removeBoard(board)
                                    }
                                }
                        }
                        if store.usesBoundedDiscoveryCatalogs, store.boardDiscovery.window?.hasMore == true {
                            Button("More boards") { Task { await store.boardDiscovery.next() } }
                                .frame(minHeight: 44).disabled(store.boardDiscovery.isLoading)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, KTDesign.scrollBottomPadding)
                    .contentShape(Rectangle())
                    .simultaneousGesture(boardSearchDismissTap)
                }
            }
        }
        // Observe the viewport without binding its offset to a row. A two-way
        // scrollPosition can re-anchor during the native refresh inset animation.
        .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01) { ids in
            guard store.usesBoundedDiscoveryCatalogs, let window = store.boardDiscovery.window else { return }
            visibleBoardIDs = Set(ids); updateBoardPins()
            let first = window.items.first(where: { ids.contains($0.id) })?.id
            let last = window.items.last(where: { ids.contains($0.id) })?.id
            firstVisibleBoardID = first
            window.visibleTaskID = first
            let search = query
            Task {
                guard store.boardDiscovery.window === window, query == search, visibleBoardIDs == Set(ids) else { return }
                await store.boardDiscovery.continueVisible(first: first, last: last)
            }
        }
        .onChange(of: boardEditorRoute?.id) { _, _ in updateBoardPins() }
        .onChange(of: query) { _, _ in cancelBoardOpening() }
        .onChange(of: store.accountSessionGeneration) { _, _ in retireCatalogPresentation() }
        .onChange(of: store.boardDiscovery.hasLostAuthority) { _, denied in if denied { retireCatalogPresentation() } }
        .task(id: store.usesBoundedDiscoveryCatalogs ? "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(query):\(store.discoveryMutationRevision)" : "legacy") {
            if store.usesBoundedDiscoveryCatalogs { await store.loadBoardDiscovery(query: query) }
        }
        .ktInteractiveKeyboardDismiss()
        .ktFloatingTabInset()
        .overlayPreferenceValue(BoardLoadingHeaderBounds.self) { header in
            if let header {
                GeometryReader { proxy in
                    ProgressView("Loading boards")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.top, min(max(0, proxy[header].maxY), proxy.size.height))
                        .accessibilityIdentifier("BoardLibraryInitialLoading")
                }
                .allowsHitTesting(false)
            }
        }
        .background(Color.ktGroupedBackground)
        .ktInlineNavigationTitle()
        .refreshable {
            if isBoardSearchFocused { dismissBoardSearchKeyboard() }
            if store.usesBoundedDiscoveryCatalogs { await store.loadBoardDiscovery(query: query) }
            else { await store.refresh() }
            await refreshAnnouncementsIfSignedIn()
        }
        .sheet(item: $boardEditorRoute) { route in
            route.editor
        }
    }

    @ViewBuilder
    private func boardLink(for board: Board) -> some View {
        if store.usesBoundedDiscoveryCatalogs {
            Button { openBoard(board) } label: {
                BoardLibraryRow(board: board, summary: store.boardDiscovery.items.first { $0.id == board.id }, usesServerCounts: true)
            }.disabled(openingBoardID == board.id)
        } else if let onOpenBoard {
            Button {
                dismissBoardSearchKeyboard()
                onOpenBoard(board.id)
            } label: {
                BoardLibraryRow(board: board)
            }
        } else {
            NavigationLink {
                BoardDetailView(boardId: board.id)
            } label: {
                BoardLibraryRow(board: board)
            }
        }
    }

    private var boardCountLabel: String {
        if store.usesBoundedDiscoveryCatalogs {
            let total = store.boardDiscovery.counts.map { $0.activeCount.addingReportingOverflow($0.archivedCount) }
            let count = total.flatMap { $0.overflow ? nil : $0.partialValue }
            return "\(CountLabelText.boards(count)) in \(store.selectedWorkspaceName)"
        }
        return "\(CountLabelText.boards(store.boards.count)) in \(store.selectedWorkspaceName)"
    }

    private func libraryState(hasRows: Bool) -> BoardLibraryState {
        if store.usesBoundedDiscoveryCatalogs {
            guard store.selectedWorkspaceId > 0 else { return store.isLoading ? .loading : .noWorkspace }
            let catalog = store.boardDiscovery
            guard catalog.query == query else { return .loading }
            return .resolve(hasRows: hasRows, count: catalog.totalCount, query: query, error: catalog.errorMessage)
        }
        if hasRows { return .rows }
        if store.isLoading { return .loading }
        return store.boards.isEmpty ? .empty : .noMatches
    }

    private func catalogWarning(_ message: String) -> some View {
        VStack(alignment: .leading) {
            AgendaWarningView(message: message)
            Button("Refresh boards") { Task { await store.loadBoardDiscovery(query: query) } }.frame(minHeight: 44)
        }
        .padding(.horizontal, KTDesign.screenPadding)
    }

    private func updateBoardPins() {
        store.boardDiscovery.window?.pinnedTaskIDs = visibleBoardIDs.union(Set([boardEditorRoute?.board.id].compactMap { $0 }.filter { $0 > 0 }))
    }

    private func presentEditor(_ board: Board) {
        boardEditorRoute = BoardEditorRoute(board: board, account: store.accountSessionGeneration, workspace: store.selectedWorkspaceId)
    }

    private func retireCatalogPresentation() {
        cancelBoardOpening()
        boardEditorRoute = nil; boardDestinationID = nil; openingBoardID = nil
        firstVisibleBoardID = nil; visibleBoardIDs = []
    }

    private func openBoard(_ board: Board) {
        cancelBoardOpening()
        let account = store.accountSessionGeneration, workspace = store.selectedWorkspaceId, search = query
        let readID = UUID(); openingBoardReadID = readID
        openingBoardID = board.id
        openingBoardTask = Task {
            guard !Task.isCancelled, openingBoardReadID == readID, query == search,
                  store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { return }
            let scalar = await store.authorizeDiscoveredBoard(id: board.id, account: account, workspace: workspace)
            guard !Task.isCancelled, openingBoardReadID == readID, query == search,
                  store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace,
                  !store.boardDiscovery.hasLostAuthority else { return }
            openingBoardID = nil
            guard scalar != nil else { return }
            if let onOpenBoard { onOpenBoard(board.id) } else { boardDestinationID = board.id }
        }
    }

    private func cancelBoardOpening() {
        openingBoardReadID = UUID(); openingBoardTask?.cancel(); openingBoardTask = nil; openingBoardID = nil
    }

    private func removeBoard(_ board: Board) {
        let account = store.accountSessionGeneration, workspace = store.selectedWorkspaceId
        Task {
            guard store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { return }
            if store.usesBoundedDiscoveryCatalogs { _ = await store.deleteDiscoveredBoard(board, account: account, workspace: workspace) }
            else { await store.deleteBoard(board) }
        }
    }

    @ViewBuilder
    private var searchField: some View {
        #if os(macOS)
        searchFieldContent
            .focusEffectDisabled()
            .ktDesktopInputSurface(
                isFocused: isBoardSearchFocused,
                horizontalPadding: 12,
                verticalPadding: 12
            )
        #else
        searchFieldContent
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(
                        isBoardSearchFocused
                            ? Color.accentColor.opacity(0.32)
                            : Color.secondary.opacity(0.18),
                        lineWidth: 1
                    )
            }
        #endif
    }

    private var searchFieldContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search boards", text: $query)
                .ktNoAutocapitalization()
                .focused($isBoardSearchFocused)
                .submitLabel(.search)
                .onSubmit {
                    dismissBoardSearchKeyboard()
                }
            if !query.isEmpty {
                Button {
                    query = ""
                    dismissBoardSearchKeyboard()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear board search")
            }
        }
    }

    private var boardSearchDismissTap: some Gesture {
        TapGesture().onEnded {
            dismissBoardSearchKeyboard()
        }
    }

    private func dismissBoardSearchKeyboard() {
        isBoardSearchFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    static func needsReplacementAnchor<Row: Identifiable>(_ current: Row.ID?, in rows: [Row]) -> Bool {
        guard let current else { return false }
        return !rows.contains { $0.id == current }
    }
}

enum BoardLibraryState: Equatable {
    case loading, rows, empty, noMatches, noWorkspace
    case failed(String)

    static func resolve(hasRows: Bool, count: Int?, query: String, error: String?) -> Self {
        if hasRows { return .rows }
        if let error { return .failed(error) }
        guard let count else { return .loading }
        guard count == 0 else { return .failed("Boards couldn’t be displayed. Refresh to try again.") }
        return query.isEmpty ? .empty : .noMatches
    }
}

struct BoardEditorRoute: Identifiable {
    let id = UUID()
    let board: Board
    let account: UInt
    let workspace: Int

    @MainActor static func create(in store: WorkspaceStore) -> Self {
        Self(board: Board(id: 0, name: "", notes: "", description: nil, createdAt: nil, archivedAt: nil, tasks: nil),
             account: store.accountSessionGeneration, workspace: store.selectedWorkspaceId)
    }

    @MainActor var editor: some View {
        BoardEditorSheet(board: board, account: account, workspace: workspace)
            .id(id)
            .ktAdaptiveSheetSizing(minimumWidth: 480, idealWidth: 560, maximumWidth: 700,
                                   minimumHeight: 360, idealHeight: 460, maximumHeight: 700)
    }
}

private struct BoardLibraryRow: View {
    @Environment(WorkspaceStore.self) private var store
    var board: Board
    var summary: DiscoveryBoard? = nil
    var usesServerCounts = false

    private var activeCount: Int? {
        if usesServerCounts { return summary?.taskCount }
        return store.taskCount(boardId: board.id)
    }

    private var columnCount: Int? {
        if usesServerCounts { return summary?.columnCount }
        return store.columns(for: board.id).count
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: [.blue, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 48, height: 48)
                .overlay {
                    Image(systemName: "rectangle.3.group")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                }
            VStack(alignment: .leading, spacing: 6) {
                Text(board.name.isEmpty ? "Untitled board" : board.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(board.notes ?? board.description ?? "No description")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 10) {
                    Label(CountLabelText.tasks(activeCount), systemImage: "checklist")
                    Label(CountLabelText.columns(columnCount), systemImage: "rectangle.split.3x1")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.25), lineWidth: 1)
        }
    }
}

struct BoardDetailView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(AnnouncementStore.self) private var announcements
    @Environment(\.ktPlatformContext) private var platform
    var boardId: Int
    var onClose: (() -> Void)? = nil
    @State private var selectedColumn = "All"
    @State private var query = ""
    @State private var isColumnManagerPresented = false
    @State private var refreshedColumnOrderBeforeDismissal = false
    @State private var taskToMove: KanbanTask?
    @State private var taskReorderContext: TaskReorderContext?
    @State private var viewport: BoardViewport?
    @State private var viewportOwner = ""
    @State private var scrollTaskID: Int?
    @State private var columnScrollPosition = ScrollPosition(idType: Int.self)
    @State private var horizontalMetrics = BoardHorizontalColumnLayout.Metrics()
    @State private var visibleColumnIDs: Set<Int> = []
    @State private var compactVisibleColumnIDs: Set<Int> = []
    @State private var prefetchColumnIDs: Set<Int> = []
    @State private var mobileColumnHeights: [Int: CGFloat] = [:]
    @State private var mobileViewportBounds: CGRect = .zero
    @State private var expandedColumnIDs: Set<Int> = []
    @AppStorage("board.iphone.layout") private var phoneLayout = PhoneBoardLayout.list
    @AppStorage(AgendaDetailPreference.board) private var detailedTasks = false
    @State private var macTaskDropState = KanbanTaskMacDropState()
    @FocusState private var isTaskSearchFocused: Bool

    private var board: Board? {
        store.discoveredBoardMetadata(id: boardId)
    }

    private var columns: [KanbanColumn] {
        viewport?.columns.map(\.column) ?? []
    }

    private var usesWideBoard: Bool {
        phoneLayout.showsColumns(on: platform)
    }

    var body: some View {
        Group {
            if usesWideBoard {
                wideBoard
            } else {
                mobileBoard
            }
        }
        #if os(macOS)
        .focusedSceneValue(\.focusWorkspaceSearch, PageSearchCommand(
            route: .init(page: .boards, selectedBoardID: boardId), focus: $isTaskSearchFocused))
        .focusedSceneValue(\.pageTaskCommand, PageTaskCommand(
            route: .init(page: .boards, selectedBoardID: boardId), enabled: !columns.isEmpty, action: startTask))
        #endif
        .navigationTitle(board?.name ?? "Board")
        .ktInlineNavigationTitle()
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        onClose()
                    } label: {
                        Label("Back to Boards", systemImage: "chevron.left")
                    }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if platform.deviceClass == .phone {
                    Menu {
                        Picker("View", selection: $phoneLayout) {
                            Label("List", systemImage: "list.bullet").tag(PhoneBoardLayout.list)
                            Label("Board", systemImage: "rectangle.split.3x1").tag(PhoneBoardLayout.board)
                        }
                        Picker("Task display", selection: $detailedTasks) {
                            Text("Compact").tag(false)
                            Text("Detailed").tag(true)
                        }
                    } label: {
                        Label("Board layout", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityValue("\(phoneLayout == .list ? "List" : "Board"), \(detailedTasks ? "Detailed" : "Compact")")
                    .accessibilityIdentifier("board-layout-menu")
                    .disabled(macTaskDropState.activeDrag != nil)
                } else if !usesWideBoard {
                    AgendaDetailMenu(detailed: $detailedTasks)
                }
                Button {
                    isColumnManagerPresented = true
                } label: {
                    Image(systemName: "rectangle.split.3x1")
                }
                .accessibilityLabel("Manage columns")
                .help("Manage columns")
                Button {
                    startTask()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add task")
                .help("Add task")
                .disabled(columns.isEmpty)
            }
            #if os(iOS)
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    isTaskSearchFocused = false
                }
                .disabled(!isTaskSearchFocused)
            }
            #endif
        }
        .onAppear {
            store.selectedBoardId = boardId
        }
        .onChange(of: usesWideBoard) {
            isTaskSearchFocused = false
            macTaskDropState = KanbanTaskMacDropState()
        }
        // Scrolling during a save updates visibility but cannot start another
        // page. Resume at the latest position even if the finger is now still.
        .onChange(of: viewport.map { $0.isLoading || $0.isSaving }) { _, busy in
            if busy == false { continueVisibleColumns() }
        }
        .onChange(of: macTaskDropState.activeDrag?.id) { _, id in
            if platform.deviceClass == .phone, id == nil {
                if let source = viewport?.phoneDragSourceColumnID {
                    viewport?.taskWindows[source]?.releaseDragSource()
                }
                viewport?.phoneDragSourceColumnID = nil
                continueVisibleColumns()
            }
        }
        .task(id: "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(boardId):\(query)") {
            let owner = "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(boardId):\(query)"
            if viewportOwner != owner {
                macTaskDropState = KanbanTaskMacDropState()
                viewport?.leavePresentation()
                viewport = nil
                viewportOwner = owner
                scrollTaskID = nil
                columnScrollPosition = ScrollPosition(idType: Int.self)
                horizontalMetrics = .init()
                visibleColumnIDs = []
                compactVisibleColumnIDs = []
                prefetchColumnIDs = []
                mobileColumnHeights = [:]
                expandedColumnIDs = []
            }
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            await store.departingBoardMoves.wait(for: boardId)
            guard !Task.isCancelled else { return }
            let owned = store.makeBoardViewport(boardId: boardId, query: query)
            viewport = owned
            selectedColumn = "All"
            store.refreshAgendaChecklistPreviews()
            await owned.refresh()
        }
        .onDisappear {
            macTaskDropState = KanbanTaskMacDropState()
            viewport?.leavePresentation()
            viewport = nil
            viewportOwner = ""
        }
        .onChange(of: columns.map(\.id)) {
            if selectedColumn != "All" && viewport?.layoutColumns.contains(where: { $0.name == selectedColumn }) != true {
                selectedColumn = "All"
            }
        }
        .onChange(of: store.isTaskEditorPresented) { _, isPresented in
            if !isPresented {
                store.refreshAgendaChecklistPreviews()
                Task { [viewport] in await viewport?.refresh() }
            }
        }
        .onChange(of: store.tagMetadataRevision) { _, _ in
            Task { [viewport] in await viewport?.refreshTagMetadata() }
        }
        .onChange(of: store.checklistPreviewReceipt) { _, receipt in
            // A saved card may already have scrolled out of the bounded window.
            // Its receipt still invalidates this workspace's board revisions.
            guard let receipt, receipt.workspaceID == store.selectedWorkspaceId else { return }
            Task { [viewport] in await viewport?.reconcileChecklistMutation() }
        }
        .sheet(isPresented: $isColumnManagerPresented, onDismiss: {
            if !refreshedColumnOrderBeforeDismissal {
                Task { [viewport] in await viewport?.refresh() }
            }
            refreshedColumnOrderBeforeDismissal = false
        }) {
            ColumnManagerSheet(boardId: boardId) { [viewport] originalFirst, desiredFirst in
                guard let viewport, self.viewport === viewport else { return }
                // If the board was at the start of this editor page, seek the
                // new leading column, not the column that used to be first.
                let anchor = viewport.visibleColumnID == originalFirst ? desiredFirst : nil
                await viewport.refresh(centeredColumnID: anchor)
                if self.viewport === viewport { refreshedColumnOrderBeforeDismissal = true }
            }
                .ktAdaptiveSheetSizing(
                    minimumWidth: 620,
                    idealWidth: 720,
                    maximumWidth: 860,
                    minimumHeight: 560,
                    idealHeight: 720,
                    maximumHeight: 940
                )
        }
        .sheet(item: $taskToMove, onDismiss: {
            Task { [viewport] in await viewport?.refresh() }
        }) { task in
            MoveTaskSheet(task: task)
        }
        .sheet(item: $taskReorderContext, onDismiss: {
            Task { [viewport] in await viewport?.refresh() }
        }) { context in
            TaskReorderSheet(column: context.column)
        }
    }

    private var mobileBoard: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    if let note = [board?.notes, board?.description].compactMap({ $0 })
                        .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 8) {
                        searchField
                        KoraShortcutButton(boardId: boardId)
                    }
                    columnFilter
                    columnNavigation
                }
                .padding(.horizontal, KTDesign.screenPadding)
                .anchorPreference(key: BoardLoadingHeaderBounds.self, value: .bounds) {
                    showsInitialBoardLoading ? $0 : nil
                }

                if showsInitialBoardLoading {
                    EmptyView()
                } else if viewport != nil && columns.isEmpty && viewport?.isLoading != true && viewport?.errorMessage == nil {
                    EmptyStateView(icon: "rectangle.split.3x1", title: "No columns yet", message: "Add a column before creating tasks.")
                        .frame(minHeight: 320)
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture().onEnded {
                            isTaskSearchFocused = false
                        })
                } else {
                    // Lightweight section slots keep preceding geometry when their
                    // bounded task windows are evicted. iPhone stays touch/compact.
                    VStack(spacing: 26) {
                        ForEach(viewport?.layoutColumns.filter { selectedColumn == "All" || $0.name == selectedColumn } ?? []) { slot in
                            VStack(alignment: .leading, spacing: 0) {
                            if let column = displayColumns.first(where: { $0.id == slot.id }),
                               viewport?.taskWindows[slot.id] != nil {
                            let columnTasks = viewport?.items(in: column.id) ?? []
                            TaskListSection(
                                title: column.columnName,
                                emptyMessage: "No tasks in this column.",
                                tasks: columnTasks,
                                store: store,
                                style: .compact,
                                detailed: detailedTasks,
                                showsEmbeddedChecklist: false,
                                displayLimit: 8,
                                accessory: reorderAccessory(for: column),
                                chrome: .column,
                                totalCount: viewport?.count(in: column.id),
                                onMoveTask: { taskToMove = $0 },
                                isLoading: viewport?.taskWindows[column.id]?.isLoading == true,
                                onMutationCompleted: { Task { [viewport] in await viewport?.refresh() } },
                                tracksScrollTargets: true,
                                layoutItems: viewport?.taskWindows[column.id]?.layoutItems,
                                retainedTaskIDs: Set(viewport?.taskWindows[column.id]?.items.map(\.id) ?? []),
                                expansion: Binding(get: { expandedColumnIDs.contains(column.id) },
                                    set: { if $0 { expandedColumnIDs.insert(column.id) }
                                           else { expandedColumnIDs.remove(column.id) } })
                            )
                                .onChange(of: viewport?.taskWindows[column.id]?.items.map(\.id)) { _, _ in
                                    if let taskID = scrollTaskID {
                                        updateVisibleTask(taskID, in: column.id)
                                    }
                                }
                                .accessibilityActions {
                                    if let window = viewport?.taskWindows[column.id] {
                                        if window.hasEarlier {
                                            Button("Load earlier tasks") { Task { await window.loadPrevious() } }
                                        }
                                        if window.hasMore {
                                            Button("Load more tasks") { Task { await window.loadNext() } }
                                        }
                                    }
                                }
                                .contentShape(Rectangle())
                                .simultaneousGesture(TapGesture().onEnded {
                                    isTaskSearchFocused = false
                                })
                                .contextMenu {
                                    Button("Add task", systemImage: "plus") {
                                        store.startTask(boardId: boardId, columnName: column.columnName)
                                    }
                                }
                            taskNavigation(for: column)
                            } else {
                                if viewport?.hasAuthoritativeEmptyColumn(slot.id) == true {
                                    TaskListSection(
                                        title: slot.name,
                                        emptyMessage: "No tasks in this column.",
                                        tasks: [], store: store, style: .compact,
                                        displayLimit: 8, chrome: .column, totalCount: 0
                                    )
                                } else {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(slot.name).font(.headline)
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text("Loading tasks…").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 72)
                                }
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .frame(height: mobileColumnHeights[slot.id] ?? 180, alignment: .topLeading)
                                .accessibilityLabel("\(slot.name), loading tasks")
                                }
                            }
                            }
                            .onGeometryChange(for: BoardColumnGeometry.self) { [bounds = mobileViewportBounds] geometry in
                                let frame = geometry.frame(in: .named("board-columns-viewport"))
                                return BoardColumnGeometry(height: frame.height,
                                    isVisible: frame.intersects(bounds),
                                    isNearViewport: BoardCompactColumnPrefetch.isNear(frame, viewport: bounds))
                            } action: { geometry in
                                if viewport?.taskWindows[slot.id] != nil, geometry.height > 0 {
                                    mobileColumnHeights[slot.id] = geometry.height
                                }
                                // Use actual viewport geometry, not a visibility
                                // callback attached to a replaced section subtree.
                                let previous = compactVisibleColumnIDs
                                let previousPrefetch = prefetchColumnIDs
                                if geometry.isVisible { compactVisibleColumnIDs.insert(slot.id) }
                                else { compactVisibleColumnIDs.remove(slot.id) }
                                if geometry.isNearViewport { prefetchColumnIDs.insert(slot.id) }
                                else { prefetchColumnIDs.remove(slot.id) }
                                if previous != compactVisibleColumnIDs || previousPrefetch != prefetchColumnIDs {
                                    continueVisibleColumns()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, KTDesign.screenPadding)
                    .padding(.bottom, KTDesign.scrollBottomPadding)
                }
            }
        }
        .coordinateSpace(name: "board-columns-viewport")
        .onDisappear {
            compactVisibleColumnIDs = []
            prefetchColumnIDs = []
        }
        .onScrollGeometryChange(for: CGRect.self) { geometry in
            CGRect(x: 0, y: geometry.contentInsets.top,
                   width: geometry.containerSize.width,
                   height: max(0, geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom))
        } action: { _, bounds in
            mobileViewportBounds = bounds
        }
        // SwiftUI owns one stable row-identity binding for both ordinary scrolling
        // and retained-window changes. Do not compete with it through a second
        // ScrollViewReader or per-row visibility-driven restoration.
        .scrollPosition(id: $scrollTaskID, anchor: .top)
        .onChange(of: scrollTaskID) { _, taskID in
            if let taskID, let column = displayColumns.first(where: {
                viewport?.taskWindows[$0.id]?.layoutItems.contains(where: { $0.id == taskID }) == true
            }) {
                updateVisibleTask(taskID, in: column.id)
            }
        }
        .ktFloatingTabInset()
        .overlayPreferenceValue(BoardLoadingHeaderBounds.self) { header in
            if let header {
                GeometryReader { proxy in
                    let top = min(max(0, proxy[header].maxY), proxy.size.height)
                    boardLoadingIndicator.padding(.top, top)
                }
                .allowsHitTesting(false)
            }
        }
        .ktInteractiveKeyboardDismiss()
        .background(Color.ktGroupedBackground)
        .refreshable {
            store.refreshAgendaChecklistPreviews()
            await viewport?.refresh()
            await refreshAnnouncementsIfSignedIn()
        }
    }

    @State private var isBoardRefreshRequested = false

    private var wideBoard: some View {
        VStack(spacing: 0) {
            if platform.deviceClass == .phone {
                HStack(spacing: 8) {
                    searchField
                    KoraShortcutButton(boardId: boardId)
                    Button("Refresh board", systemImage: "arrow.clockwise") {
                        Task { await refreshBoard() }
                    }
                    .labelStyle(.iconOnly)
                    .ktMinimumInteractionTarget()
                    .disabled(viewport?.isForegroundLoading == true || isBoardRefreshRequested)
                }
                .padding(.horizontal, KTDesign.screenPadding)
                .padding(.vertical, 8)
            } else {
                wideBoardToolbar
            }
            columnNavigation.padding(.horizontal)
            if showsInitialBoardLoading {
                boardLoadingIndicator
            } else {
                horizontalColumns
            }
        }
        // Replacing a search can temporarily remove every column. The toolbar
        // should stay where the user typed, including while a move is finishing.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.ktGroupedBackground)
    }

    private var wideBoardToolbar: some View {
        GlassToolbar {
            TextField("Search tasks", text: $query)
                #if os(macOS)
                .focused($isTaskSearchFocused)
                .textFieldStyle(.plain)
                #else
                .textFieldStyle(.roundedBorder)
                #endif
                .frame(maxWidth: 360)
            Spacer()
            AgendaDetailMenu(detailed: $detailedTasks)
                .disabled(macTaskDropState.activeDrag != nil)
            Button {
                Task { await refreshBoard() }
            } label: {
                Label("Refresh board", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            #if os(macOS)
            // Reserve the target outside the native styled label.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            #endif
            .disabled(viewport?.isForegroundLoading == true || isBoardRefreshRequested)
            .accessibilityValue(isBoardRefreshRequested && viewport?.isSaving == true
                ? "Waiting for task moves to save" : "")
            .help("Refresh board")
        }
        .padding()
    }

    @ViewBuilder
    private var horizontalColumns: some View {
        if columns.isEmpty {
            if viewport != nil && viewport?.isLoading != true && viewport?.errorMessage == nil {
                EmptyStateView(icon: "rectangle.split.3x1", title: "No columns yet", message: "Create a column to start organizing this board.")
            }
        } else {
            GeometryReader { geometry in
                // The phone's tab bar already reserves its own safe area.
                let bottomInset: CGFloat = platform.deviceClass == .phone ? 4 : BoardHorizontalColumnLayout.padding
                let columnWidth = BoardHorizontalColumnLayout.columnWidth(
                    containerWidth: geometry.size.width, isPhone: platform.deviceClass == .phone
                )
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: BoardHorizontalColumnLayout.spacing) {
                        ForEach(viewport?.layoutColumns ?? []) { slot in
                            Group {
                                if let column = columns.first(where: { $0.id == slot.id }),
                                   viewport?.taskWindows[slot.id] != nil {
                                    wideColumn(for: column)
                                } else {
                                    WideColumnLoadingPlaceholder(slot: slot)
                                }
                            }
                            .frame(width: columnWidth)
                            .frame(minHeight: max(0, geometry.size.height - bottomInset))
                            .id(slot.id)
                        }
                    }
                    .scrollTargetLayout()
                    .frame(minHeight: max(0, geometry.size.height - bottomInset), alignment: .top)
                    .padding(.horizontal, BoardHorizontalColumnLayout.padding)
                    .padding(.bottom, bottomInset)
                }
                .coordinateSpace(name: "wide-board-columns-viewport")
                .scrollTargetBehavior(PhoneColumnAlignment(
                    centeredWidth: BoardHorizontalColumnLayout.centersLane(isPhone: platform.deviceClass == .phone,
                        viewportWidth: geometry.size.width, columnWidth: columnWidth)
                        ? columnWidth : nil
                ))
                .scrollPosition($columnScrollPosition)
                .onScrollGeometryChange(for: BoardHorizontalColumnLayout.Metrics.self) { geometry in
                    // Normalize native content insets (including the iPad
                    // split-view sidebar) to ScrollPosition's content origin.
                    .init(offset: geometry.contentOffset.x + geometry.contentInsets.leading,
                          viewportWidth: geometry.containerSize.width - geometry.contentInsets.leading - geometry.contentInsets.trailing,
                          columnWidth: columnWidth)
                } action: { _, metrics in
                    horizontalMetrics = metrics
                }
                .onScrollGeometryChange(for: Set<Int>.self) { [slots = viewport?.layoutColumns ?? []] geometry in
                    // Fixed logical slots let the scroll container itself
                    // identify visible columns, independently of nested task
                    // targets and callbacks on replaced column subtrees.
                    BoardHorizontalColumnLayout.visibleIDs(in: slots,
                        offset: geometry.contentOffset.x + geometry.contentInsets.leading,
                        viewportWidth: geometry.containerSize.width - geometry.contentInsets.leading - geometry.contentInsets.trailing,
                        columnWidth: columnWidth)
                } action: { _, ids in
                    visibleColumnIDs = ids
                    continueVisibleColumns()
                }
                .scrollIndicators(.visible)
                .scrollIndicatorsFlash(onAppear: platform.deviceClass == .phone && (viewport?.layoutColumns.count ?? 0) > 1)
            }
        }
    }

    @ViewBuilder
    private func wideColumn(for column: KanbanColumn) -> some View {
        WideColumnView(
            column: column,
            columns: columns.filter { viewport?.taskWindows[$0.id] != nil },
            viewport: viewport,
            detailed: detailedTasks,
            onMoveTask: { taskToMove = $0 },
            macDropState: $macTaskDropState,
            allowsOrdering: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
    }

    private func refreshAnnouncementsIfSignedIn() async {
        await announcements.refresh(isSignedIn: store.isSignedIn)
    }

    private func refreshBoard() async {
        guard !isBoardRefreshRequested else { return }
        isBoardRefreshRequested = true
        defer { isBoardRefreshRequested = false }
        let owner = viewportOwner
        guard let requestedViewport = viewport,
              await requestedViewport.waitForPendingMoves(),
              viewportOwner == owner, viewport === requestedViewport else { return }
        let columnAnchor = horizontalMetrics.refreshAnchor(in: requestedViewport.layoutColumns,
            visibleIDs: visibleColumnIDs, isPhone: usesWideBoard && platform.deviceClass == .phone)
        let columnIDs = requestedViewport.layoutColumns.map(\.id)
        let offset = horizontalMetrics.offset
        store.refreshAgendaChecklistPreviews()
        await requestedViewport.refresh(centeredColumnID: columnAnchor?.centeredID)
        // One native position owner restores the measured offset, not a stale
        // ID binding populated before lazy header/task-window replacement.
        // If the server changed the column layout, use the surviving real ID.
        if viewportOwner == owner, viewport === requestedViewport, let columnAnchor,
           requestedViewport.layoutColumns.contains(where: { $0.id == columnAnchor.id }) {
            if requestedViewport.layoutColumns.map(\.id) == columnIDs {
                columnScrollPosition.scrollTo(x: offset)
            } else {
                columnScrollPosition.scrollTo(id: columnAnchor.id, anchor: columnAnchor.centeredID == nil ? .leading : .center)
            }
        }
        await refreshAnnouncementsIfSignedIn()
    }

    private var displayColumns: [KanbanColumn] {
        if selectedColumn == "All" {
            return columns
        }
        return columns.filter { $0.columnName == selectedColumn }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search tasks", text: $query)
                .focused($isTaskSearchFocused)
                // On the phone board the clear button fits in the field's
                // existing touch height, without pushing the column headers down.
                .padding(.vertical, usesWideBoard ? 12 : 0)
                .frame(minHeight: usesWideBoard ? 44 : nil)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .ktMinimumInteractionTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear task search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, usesWideBoard ? 0 : 12)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isTaskSearchFocused ? Color.accentColor.opacity(0.32) : Color.secondary.opacity(0.18), lineWidth: 1)
        }
    }

    private var columnFilter: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                filterChip("All", count: viewport?.matchedTaskCount ?? 0)
                ForEach(viewport?.layoutColumns ?? []) { column in
                    filterChip(column.name, count: viewport?.count(in: column.id) ?? 0)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
    }

    private func filterChip(_ name: String, count: Int) -> some View {
        Button {
            isTaskSearchFocused = false
            selectedColumn = name
            if let id = viewport?.layoutColumns.first(where: { $0.name == name })?.id {
                Task { await viewport?.continueAtColumn(id) }
            }
        } label: {
            Text("\(name) \(count)")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(selectedColumn == name ? Color.accentColor : Color.ktSecondaryGroupedBackground, in: Capsule())
                .foregroundStyle(selectedColumn == name ? .white : .primary)
                .ktMinimumInteractionTarget()
        }
        .buttonStyle(.plain)
    }

    private func startTask() {
        if platform.deviceClass == .phone && usesWideBoard {
            let focused = horizontalMetrics.centeredColumn(in: viewport?.layoutColumns ?? [])
            store.startTask(boardId: boardId, columnName: focused?.name ?? columns.first?.columnName)
            return
        }
        store.startTask(boardId: boardId, columnName: selectedColumn == "All" ? columns.first?.columnName : selectedColumn)
    }

    private func reorderAccessory(for column: KanbanColumn) -> AnyView {
        return AnyView(
            BoardTaskReorderButton(columnName: column.columnName,
                                   isEnabled: (viewport?.count(in: column.id) ?? 0) >= 2) {
                taskReorderContext = TaskReorderContext(column: column)
            }
        )
    }

    @ViewBuilder
    private var columnNavigation: some View {
        if let notice = viewport?.moveConflictNotice {
            HStack {
                Text(notice).font(.callout)
                Button("Dismiss") { viewport?.dismissMoveConflictNotice() }
                    .ktMinimumInteractionTarget()
            }
        }

        HStack {
            if let message = viewport?.errorMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                Button("Try again") { Task { await refreshBoard() } }
            }
        }
        .disabled(viewport?.isLoading == true || viewport?.isSaving == true)
    }

    private var showsInitialBoardLoading: Bool {
        viewport?.isLoading == true && viewport?.layoutColumns.isEmpty == true
    }

    private var boardLoadingIndicator: some View {
        ProgressView("Loading board")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityIdentifier("BoardInitialLoading")
    }

    private func continueVisibleColumns() {
        // Do not replace a source/drop-target view while a native drag owns it.
        guard macTaskDropState.acceptableDrag == nil || viewport?.phoneDragSourceColumnID != nil else { return }
        Task {
            // Geometry callbacks arrive as a batch. Read the latest set when
            // this task runs, not an intermediate snapshot from that batch.
            await viewport?.continueAtVisibleColumns(usesWideBoard ? visibleColumnIDs : compactVisibleColumnIDs,
                prefetchIDs: usesWideBoard ? [] : prefetchColumnIDs)
        }
    }

    @ViewBuilder
    private func taskNavigation(for column: KanbanColumn) -> some View {
        if let window = viewport?.taskWindows[column.id] {
            HStack {
                if let message = window.errorMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Try again") { Task { await window.refresh() } }
                }
            }
            .disabled(window.isLoading || viewport?.isSaving == true)
        }
    }

    private func updateVisibleTask(_ taskID: Int, in columnID: Int) {
        guard let window = viewport?.taskWindows[columnID],
              window.layoutItems.contains(where: { $0.id == taskID }) else { return }
        window.visibleTaskID = taskID
        Task { await viewport?.continueTasks(in: columnID) }
    }
}

private struct TaskReorderContext: Identifiable {
    var column: KanbanColumn

    var id: Int {
        column.id
    }
}

private struct BoardLoadingHeaderBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

nonisolated private struct BoardColumnGeometry: Equatable, Sendable {
    let height: CGFloat
    let isVisible: Bool
    let isNearViewport: Bool
}

nonisolated enum BoardCompactColumnPrefetch {
    static func isNear(_ frame: CGRect, viewport: CGRect) -> Bool {
        guard !frame.isNull, !viewport.isNull, viewport.width > 0, viewport.height > 0 else { return false }
        return frame.intersects(viewport.insetBy(dx: 0, dy: -viewport.height * 0.6))
    }
}

private struct PhoneColumnAlignment: ScrollTargetBehavior {
    let centeredWidth: CGFloat?

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard let centeredWidth, context.axes.contains(.horizontal) else { return }
        // Snap the viewport, not the card's leading edge: its origin includes
        // the board's outer padding whereas the desired scroll offset does not.
        let stride = centeredWidth + BoardHorizontalColumnLayout.spacing
        let maxOffset = max(0, context.contentSize.width - context.containerSize.width)
        let offset = (target.rect.minX / stride).rounded() * stride
        target.rect.origin.x = min(maxOffset, max(0, offset))
        target.rect.size.width = context.containerSize.width
        target.anchor = .topLeading
    }
}

nonisolated enum BoardHorizontalColumnLayout {
    enum RefreshAnchor: Equatable {
        case centered(Int)
        case leading(Int)

        var id: Int {
            switch self {
            case .centered(let id), .leading(let id): id
            }
        }

        var centeredID: Int? {
            if case let .centered(id) = self { id } else { nil }
        }
    }

    struct Metrics: Equatable {
        var offset: CGFloat = 0
        var viewportWidth: CGFloat = 0
        var columnWidth: CGFloat = 0

        func refreshAnchor(in slots: [BoardColumnLayoutIdentity], visibleIDs: Set<Int>, isPhone: Bool) -> RefreshAnchor? {
            if centersLane(isPhone: isPhone, viewportWidth: viewportWidth, columnWidth: columnWidth),
               let column = centeredColumn(in: slots) {
                return .centered(column.id)
            }

            return slots.first(where: { visibleIDs.contains($0.id) }).map { .leading($0.id) }
        }

        func centeredColumn(in slots: [BoardColumnLayoutIdentity]) -> BoardColumnLayoutIdentity? {
            guard !slots.isEmpty, offset.isFinite, viewportWidth.isFinite, viewportWidth > 0,
                  columnWidth.isFinite, columnWidth > 0 else { return nil }
            let center = offset + viewportWidth / 2 - padding
            let index = floor((center + spacing / 2) / (columnWidth + spacing))
            return slots[Int(min(CGFloat(slots.count - 1), max(0, index)))]
        }
    }

    static let width: CGFloat = 320
    static let spacing: CGFloat = 14
    static let padding: CGFloat = 16

    static func centersLane(isPhone: Bool, viewportWidth: CGFloat, columnWidth: CGFloat) -> Bool {
        isPhone && viewportWidth > 0 && columnWidth > 0 && columnWidth + 2 * padding >= viewportWidth
    }

    static func columnWidth(containerWidth: CGFloat, isPhone: Bool) -> CGFloat {
        // Center one lane in portrait; wide phones can show neighboring lanes.
        isPhone ? max(1, min(420, containerWidth - 2 * padding)) : width
    }

    static func visibleIDs(in columns: [BoardColumnLayoutIdentity], offset: CGFloat,
                           viewportWidth: CGFloat, columnWidth: CGFloat = width) -> Set<Int> {
        guard offset.isFinite, viewportWidth.isFinite, viewportWidth > 0 else { return [] }
        let end = offset + viewportWidth
        return Set(columns.enumerated().compactMap { index, column in
            let start = padding + CGFloat(index) * (columnWidth + spacing)
            return start < end && start + columnWidth > offset ? column.id : nil
        })
    }
}

private struct TaskReorderSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var column: KanbanColumn
    @State private var window: BoardTaskWindow?
    @State private var orderedTasks: [KanbanTask] = []
    @State private var isSaving = false

    private var hasDraft: Bool { orderedTasks.map(\.id) != window?.items.map(\.id) }

    var body: some View {
        NavigationStack {
            List {
                if window?.hasEarlier == true {
                    Button("Earlier tasks") { Task { await readEarlier() } }
                        .disabled(hasDraft || isSaving || window?.isLoading == true)
                }
                Section {
                    ForEach(orderedTasks) { task in
                        TaskReorderRow(task: task)
                    }
                    .onMove { source, destination in
                        orderedTasks.move(fromOffsets: source, toOffset: destination)
                    }
                    .moveDisabled(isSaving || window?.isLoading == true)
                } header: {
                    let count = window?.totalCount ?? 0
                    Text(count == 1 ? "1 active task" : "\(count) active tasks")
                } footer: {
                    Text("Drag tasks higher or lower to set their manual order in this column.")
                }
                if window?.hasMore == true {
                    Button("More tasks") { Task { await readMore() } }
                        .disabled(hasDraft || isSaving || window?.isLoading == true)
                }
                if let message = window?.errorMessage {
                    Text(message).foregroundStyle(.secondary)
                    Button("Try again") { Task { await refreshWindow() } }
                        .disabled(isSaving || hasDraft)
                }
                if window?.isLoading == true && orderedTasks.isEmpty { ProgressView("Loading tasks") }
            }
            .modifier(TaskReorderListChrome())
            .navigationTitle("Reorder \(column.columnName)")
            .modifier(TaskReorderNavigationChrome())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Order") {
                        Task {
                            guard let window, !isSaving else { return }
                            isSaving = true
                            let saved = await store.saveBoardTaskOrder(column: column,
                                desiredIDs: orderedTasks.map(\.id), window: window)
                            guard self.window === window else { return }
                            orderedTasks = window.items
                            isSaving = false
                            if saved { dismiss() }
                        }
                    }
                    .disabled(orderedTasks.count < 2 || window?.canWrite != true || isSaving)
                }
            }
        }
        .task(id: "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(column.id)") {
            window?.close()
            isSaving = false
            window = store.makeBoardTaskWindow(boardId: column.boardId, columnId: column.id)
            await refreshWindow()
        }
        .onDisappear { window?.close() }
        .ktAdaptiveSheetSizing(
            minimumWidth: 480,
            idealWidth: 580,
            maximumWidth: 720,
            minimumHeight: 440,
            idealHeight: 620,
            maximumHeight: 860
        )
    }

    private func refreshWindow() async {
        guard let window else { return }
        await window.refresh()
        guard self.window === window else { return }
        orderedTasks = window.items
    }

    private func readMore() async {
        guard let window else { return }
        window.visibleTaskID = orderedTasks.last?.id
        await window.loadNext()
        guard self.window === window else { return }
        orderedTasks = window.items
    }

    private func readEarlier() async {
        guard let window else { return }
        window.visibleTaskID = orderedTasks.first?.id
        await window.loadPrevious()
        guard self.window === window else { return }
        orderedTasks = window.items
    }
}

private struct TaskReorderListChrome: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .listStyle(.inset)
        #else
        content
            .listStyle(.insetGrouped)
            .environment(\.editMode, .constant(.active))
        #endif
    }
}

private struct TaskReorderNavigationChrome: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        content
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

private struct TaskReorderRow: View {
    var task: KanbanTask

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.title.isEmpty ? "Untitled task" : task.title)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 8)
                ReorderPriorityPill(priority: task.effectivePriority)
            }
            HStack(spacing: 12) {
                if let dueText = TaskDateGrouping.dueText(task) {
                    Label(dueText, systemImage: "calendar")
                }
                Label(stepSummary, systemImage: "checklist")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var stepSummary: String {
        "\(task.effectiveCompletedChecklistCount)/\(task.effectiveChecklistCount)"
    }
}

private struct ReorderPriorityPill: View {
    var priority: Priority

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(priority.color)
                .frame(width: 6, height: 6)
            Text(priority.rawValue)
                .lineLimit(1)
        }
        .font(.caption2.weight(.bold))
        .foregroundStyle(priority.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(priority.color.opacity(0.12), in: Capsule())
    }
}

/// Reserve the same header/content inset as a hydrated wide column. This is a
/// read-only placeholder: it must not pretend to be an admitted drop target.
private struct WideColumnLoadingPlaceholder: View {
    let slot: BoardColumnLayoutIdentity

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(ColorParser.color(hex: slot.colorHex))
                    .frame(width: 10, height: 10)
                Text(slot.name).font(.headline)
                Spacer()
                Text("\(slot.taskCount)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.secondary.opacity(0.12), in: Capsule())
            }
            WideColumnLoadingStatus()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius))
    }
}

private struct WideColumnLoadingStatus: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Loading tasks…").font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading tasks")
    }
}

private struct WideColumnView: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ktPlatformContext) private var platform
    var column: KanbanColumn
    var columns: [KanbanColumn]
    var viewport: BoardViewport?
    var detailed: Bool
    var onMoveTask: (KanbanTask) -> Void
    private var tasks: [KanbanTask] { store.remainingTaskRows(viewport?.items(in: column.id) ?? []) }
    private var taskWindow: BoardTaskWindow? { viewport?.taskWindows[column.id] }
    @State private var isDropTargeted = false
    @State private var scrollTaskID: Int?
    @Binding var macDropState: KanbanTaskMacDropState
    var allowsOrdering = true
    @State private var taskDropFrames: [Int: CGRect] = [:]
    @State private var visibleChecklistTaskIDs: Set<Int> = []
    #if os(macOS)
    @State private var macDragTerminationMonitor: Any?
    #endif

    private var dropCoordinateSpace: String {
        "kanban-column-drop-\(column.id)"
    }

    private var previewHeight: CGFloat { max(44, macDropState.acceptableDrag?.cardSize.height ?? 44) }
    private var previewSlot: BoardDragSlot? {
        guard let target = macDropState.visualTarget, target.columnID == column.id else { return nil }
        return target.beforeTaskID.map(BoardDragSlot.before) ?? .end
    }
    private var hidesSource: Bool { macDropState.visualTarget != nil }
    private func isSource(_ task: KanbanTask) -> Bool {
        macDropState.acceptableDrag?.payload.taskId == task.id &&
            (hidesSource || taskWindow?.items.contains(where: { $0.id == task.id }) == false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(ColorParser.color(hex: column.colorHex))
                    .frame(width: 10, height: 10)
                Text(column.columnName)
                    .font(.headline)
                Spacer()
                Text("\(viewport?.count(in: column.id) ?? 0)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.secondary.opacity(0.12), in: Capsule())
            }
            .padding(.horizontal)

            ScrollView {
                LazyVStack(spacing: 9) {
                    if tasks.isEmpty && taskWindow?.needsVisibleLoadingPlaceholder == true {
                        WideColumnLoadingStatus()
                    } else if tasks.isEmpty && previewSlot == nil {
                        EmptyColumnTaskDropTarget(
                            externallyTargeted: externalEmptyDropTargeted
                        ) { dropped in
                            handleDrop(dropped, beforeTaskId: nil)
                        }
                    }

                    ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                        taskCard(task, index: index)
                    }

                    if previewSlot == .end {
                        BoardDragPlaceholder(height: previewHeight)
                    }

                    Button {
                        store.startTask(boardId: column.boardId, columnName: column.columnName)
                    } label: {
                        Label("Add task", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .scrollTargetLayout()
                // Keep cards aligned with the header, but let the native scrollbar
                // use the column's outer inset instead of covering the cards.
                .padding(.horizontal)
            }
            .contentMargins(.horizontal, 3, for: .scrollIndicators)
            .onScrollTargetVisibilityChange(idType: Int.self) { ids in
                let visible = Set(ids).subtracting(macDropState.acceptableDrag.map { [$0.payload.taskId] } ?? [])
                taskWindow?.visibleTaskID = tasks.first(where: { visible.contains($0.id) })?.id
                continueVisibleTasks()
            }
            .scrollPosition(id: $scrollTaskID, anchor: .top)
            taskWindowStatus
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top)
        .padding(.bottom, platform.deviceClass == .phone ? 6 : nil)
        .contentShape(Rectangle())
        .background(
            showsDropTarget ? Color.accentColor.opacity(0.10) : Color.clear,
            in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
        )
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(showsDropTarget ? Color.accentColor.opacity(0.75) : Color.clear, lineWidth: 2)
        }
        .coordinateSpace(name: dropCoordinateSpace)
        .onPreferenceChange(TaskDropFramePreferenceKey.self) { taskDropFrames = $0 }
        .onDrop(
            of: [.kanbanTaskDragPayload],
            delegate: KanbanTaskMacColumnDropDelegate(
                activeDrag: { macDropState.acceptableDrag },
                canAccept: canAcceptMacDrop,
                beforeTaskID: beforeTaskID,
                updateTarget: updateMacDropTarget,
                clearTarget: clearMacDropTarget,
                performMove: performMacDrop,
                completeTransfer: completeMacDropTransfer
            )
        )
        .overlay {
            #if os(macOS)
            macDragGhostOverlay
            #endif
        }
        .onDisappear {
            let isPhoneDragSource = platform.deviceClass == .phone &&
                macDropState.activeDrag?.payload.sourceColumnId == column.id
            if !isPhoneDragSource { taskWindow?.releaseDragSource() }
            #if os(macOS)
            removeMacDragTerminationMonitor()
            #endif
            // Horizontal autoscroll can remove a phone source's lazy view.
            // The native session, not that view, owns cancellation.
            if isPhoneDragSource { return }
            if macDropState.activeDrag?.payload.sourceColumnId == column.id {
                macDropState = KanbanTaskMacDropState()
            } else { clearMacDropTarget() }
        }
        .onChange(of: taskWindow?.canWrite) { _, writable in
            if writable != true { clearMacDropTarget() }
        }
        .onChange(of: viewport?.errorMessage) { _, error in
            if error != nil { macDropState = KanbanTaskMacDropState() }
        }
        .onChange(of: macDropState.acceptableDrag?.id) { _, dragID in
            if dragID == nil {
                continueVisibleTasks()
            }
        }
        .onChange(of: macDropState.activeDrag?.id) { _, dragID in
            if dragID == nil { taskWindow?.releaseDragSource() }
        }
    }

    private func continueVisibleTasks() {
        let dragID = macDropState.acceptableDrag?.id
        let window = taskWindow
        Task {
            await viewport?.continueTasks(in: column.id) {
                macDropState.acceptableDrag?.id == dragID && taskWindow === window
            }
        }
    }

    private func taskCard(_ task: KanbanTask, index: Int) -> some View {
        let dragPayload = KanbanTaskDragPayload(
            workspaceId: task.workspaceId ?? store.selectedWorkspaceId,
            boardId: task.boardId,
            taskId: task.id,
            sourceColumnId: column.id
        )

        let card = TaskCardView(
            task: task,
            boardName: nil,
            tagCatalog: store.tagCatalog,
            showsColumn: false,
            detailed: detailed,
            checklistVisibility: visibleChecklistTaskIDs.contains(task.id),
            onMoveToColumn: platform.deviceClass == .phone ? { onMoveTask(task) } : nil,
            onOpen: {
                Task { await store.openTask(task) }
            },
            onToggleStep: { step in
                Task { await store.toggleChecklistStep(step, for: task) }
            }
        )
        .onAppear {
            recordRenderedCard(taskID: task.id, index: index)
        }
        .onChange(of: "\(column.id):\(index):\(task.category)") {
            recordRenderedCard(taskID: task.id, index: index)
        }
        .accessibilityActions {
            moveToColumnAccessibilityActions(for: task)
        }
        return dragSource(withBoardContextMenu(card, task: task), payload: dragPayload)
        // Keep the source subtree and native gesture identity alive. Native
        // layout removes its occupied space, realizing newly exposed neighbors.
        .frame(height: isSource(task) ? previewHeight : nil, alignment: .top)
        .opacity(isSource(task) ? 0 : 1)
        .frame(height: isSource(task) ? 0 : nil, alignment: .top)
        .clipped()
        .padding(.bottom, isSource(task) ? -9 : 0)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: TaskDropFramePreferenceKey.self,
                    value: [task.id: proxy.frame(in: .named(dropCoordinateSpace))]
                )
            }
        }
        .padding(.top, previewSlot == .before(task.id) ? previewHeight + 9 : 0)
        .overlay(alignment: .top) {
            if previewSlot == .before(task.id) {
                BoardDragPlaceholder(height: previewHeight)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("board-task-\(task.id)")
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            if visible { visibleChecklistTaskIDs.insert(task.id) }
            else { visibleChecklistTaskIDs.remove(task.id) }
        }
    }

    @ViewBuilder
    private func withBoardContextMenu<Content: View>(_ card: Content, task: KanbanTask) -> some View {
        // On phone a stationary long press starts the native drag. Presenting
        // a context menu on that same card can crash UIKit as its source moves.
        if platform.deviceClass == .phone {
            card
        } else {
            card.contextMenu { moveToColumnMenu(for: task) }
        }
    }

    @ViewBuilder
    private func dragSource<Content: View>(_ content: Content, payload: KanbanTaskDragPayload) -> some View {
        #if os(macOS)
        BoardMacDragSource(
            content: content.environment(store).environment(\.ktPlatformContext, platform),
            payload: payload,
            began: { image in
                beginMacDrag(payload)
                macDropState.setPreviewImage(image, for: payload)
            },
            ended: { endDrag(payload) })
        #else
        BoardTouchDragSource(content: content.environment(store).environment(\.ktPlatformContext, platform),
            provider: { KanbanTaskMacDragProvider.make(for: payload) },
            began: { beginMacDrag(payload) }, ended: { endDrag(payload) })
        #endif
    }

    private func endDrag(_ payload: KanbanTaskDragPayload) {
        guard macDropState.activeDrag?.payload == payload else { return }
        withMacDropTransaction { macDropState = KanbanTaskMacDropState() }
    }

    @ViewBuilder
    private func moveToColumnMenu(for task: KanbanTask) -> some View {
        Menu("Move to Column", systemImage: "arrow.right.circle") {
            ForEach(columns.filter { $0.id != column.id }) { destination in
                Button(destination.columnName) {
                    _ = viewport?.move(taskID: task.id, to: destination.id, beforeID: nil)
                }
            }
            Button("Other column...") { onMoveTask(task) }
        }
    }

    @ViewBuilder
    private func moveToColumnAccessibilityActions(for task: KanbanTask) -> some View {
        ForEach(columns.filter { $0.id != column.id }) { destination in
            Button("Move to \(destination.columnName)") {
                _ = viewport?.move(taskID: task.id, to: destination.id, beforeID: nil)
            }
        }
        Button("Move to another column") { onMoveTask(task) }
    }

    @ViewBuilder
    private func topDropIndicator(for task: KanbanTask) -> some View {
        #if os(macOS)
        TaskInsertionDropIndicator(
            isTargeted: isMacDropTargeted(beforeTaskID: task.id)
        )
        .offset(y: -9)
        .zIndex(2)
        #else
        TaskInsertionDropOverlay { dropped in
            handleDrop(dropped, beforeTaskId: task.id)
        }
        .offset(y: -9)
        .zIndex(2)
        #endif
    }

    @ViewBuilder
    private var bottomDropIndicator: some View {
        #if os(macOS)
        TaskInsertionDropIndicator(
            isTargeted: isMacDropTargeted(beforeTaskID: nil)
        )
        .offset(y: 9)
        .zIndex(2)
        #else
        TaskInsertionDropOverlay { dropped in
            handleDrop(dropped, beforeTaskId: nil)
        }
        .offset(y: 9)
        .zIndex(2)
        #endif
    }

    private var externalEmptyDropTargeted: Bool? {
        isMacDropTargeted(beforeTaskID: nil)
    }

    private var showsDropTarget: Bool {
        macDropState.visualTarget?.columnID == column.id
    }

    private func beforeTaskID(at location: CGPoint) -> Int? {
        resolvedSlot(at: location)?.beforeID
    }

    private func resolvedSlot(at location: CGPoint) -> BoardDragSlot? {
        guard let drag = macDropState.acceptableDrag else { return nil }
        var slotFrame: CGRect?
        if case let .before(id) = previewSlot, let frame = taskDropFrames[id] {
            slotFrame = CGRect(x: frame.minX, y: frame.minY - previewHeight - 9,
                               width: frame.width, height: previewHeight + 9)
        } else if previewSlot == .end, let last = tasks.last(where: { $0.id != drag.payload.taskId }),
                  let frame = taskDropFrames[last.id] {
            slotFrame = CGRect(x: frame.minX, y: frame.maxY, width: frame.width, height: previewHeight + 9)
        }
        return BoardDragPreviewGeometry.slot(ids: tasks.map(\.id), sourceID: drag.payload.taskId,
            frames: taskDropFrames, y: location.y, hasEarlier: taskWindow?.hasEarlier != false,
            hasMore: taskWindow?.hasMore != false, current: previewSlot, placeholder: slotFrame)
    }

    private func isMacDropTargeted(beforeTaskID: Int?) -> Bool {
        macDropState.visualTarget?.columnID == column.id &&
            macDropState.visualTarget?.beforeTaskID == beforeTaskID
    }

    private func beginMacDrag(_ payload: KanbanTaskDragPayload) {
        guard allowsOrdering, viewport?.isSaving != true else { return }
        taskWindow?.retainDragSource(taskID: payload.taskId)
        if platform.deviceClass == .phone { viewport?.phoneDragSourceColumnID = column.id }
        #if os(macOS)
        removeMacDragTerminationMonitor()
        #endif
        let trace = KanbanDropDiagnostics.begin(
            taskID: payload.taskId,
            sourceColumnID: payload.sourceColumnId
        )
        withMacDropTransaction {
            macDropState.beginDrag(payload, trace: trace,
                cardSize: taskDropFrames[payload.taskId]?.size ?? CGSize(width: 280, height: 100))
        }
        #if os(macOS)
        if let dragID = macDropState.activeDrag?.id {
            installMacDragTerminationMonitor(
                dragID: dragID,
                trace: trace
            )
        }
        #endif
    }

    #if os(macOS)
    private func installMacDragTerminationMonitor(
        dragID: UUID,
        trace: KanbanDropTrace
    ) {
        macDragTerminationMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown]
        ) { event in
            let didCancel = event.type == .keyDown &&
                event.keyCode == 53
            guard didCancel else {
                return event
            }

            withMacDropTransaction {
                macDropState.clearVisualTarget(dragID: dragID)
            }
            KanbanDropDiagnostics.record(
                "source.escape.visualsCleared",
                trace: trace
            )
            removeMacDragTerminationMonitor()
            return event
        }
    }

    private func removeMacDragTerminationMonitor() {
        guard let macDragTerminationMonitor else {
            return
        }
        NSEvent.removeMonitor(macDragTerminationMonitor)
        self.macDragTerminationMonitor = nil
    }
    #endif

    private func recordRenderedCard(taskID: Int, index: Int) {
        guard let trace = withMacDropTransaction({
            macDropState.takeRenderTrace(
                taskID: taskID,
                columnID: column.id
            )
        }) else {
            return
        }
        KanbanDropDiagnostics.cardRendered(
            trace: trace,
            columnID: column.id,
            index: index
        )
    }

    private func canAcceptMacDrop(_ payload: KanbanTaskDragPayload) -> Bool {
        return allowsOrdering && viewport?.isSaving != true
            && viewport?.allowsMoveReadState(taskID: payload.taskId, from: payload.sourceColumnId, to: column.id) == true
            && viewport?.errorMessage == nil && taskWindow?.canWrite == true && TaskDropPolicy.accepts(
            payload: payload,
            destinationBoardID: column.boardId,
            selectedWorkspaceID: store.selectedWorkspaceId,
            availableTaskIDs: Set(viewport?.columns.flatMap { viewport?.items(in: $0.id).map(\.id) ?? [] } ?? [])
        )
    }

    private func updateMacDropTarget(
        _ drag: KanbanTaskMacDrag,
        _ requestedBeforeTaskID: Int?,
        _ location: CGPoint
    ) -> Bool {
        guard let slot = resolvedSlot(at: location) else { clearMacDropTarget(); return false }
        let target = KanbanTaskMacDropTarget(
            columnID: column.id,
            beforeTaskID: slot.beforeID,
            location: location
        )
        let previousTarget = macDropState.visualTarget
        let didUpdate = withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            macDropState.updateTarget(
                dragID: drag.id,
                target: target
            )
        }
        guard didUpdate else {
            clearMacDropTarget()
            return false
        }
        if previousTarget?.columnID != target.columnID ||
            previousTarget?.beforeTaskID != target.beforeTaskID {
            KanbanDropDiagnostics.record(
                "swiftui.destination.target.updated",
                trace: drag.trace,
                details: "column=\(column.id) beforeTask=\(requestedBeforeTaskID.map(String.init) ?? "end")"
            )
        }
        return true
    }

    private func clearMacDropTarget() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            macDropState.clearTarget(
                columnID: column.id
            )
        }
    }

    private func performMacDrop(
        _ drag: KanbanTaskMacDrag,
        _ requestedBeforeTaskID: Int?
    ) -> Bool {
        KanbanDropDiagnostics.record(
            "swiftui.performDrop.commitAttempt",
            trace: drag.trace,
            details: "column=\(column.id) beforeTask=\(requestedBeforeTaskID.map(String.init) ?? "end")"
        )
        // Commit only the validated visual slot, never infer append from an
        // unmounted/partial boundary. Claim clears preview without animation.
        guard let slot = previewSlot else {
            KanbanDropDiagnostics.record("swiftui.performDrop.noValidatedSlot", trace: drag.trace,
                details: "column=\(column.id) retained=\(tasks.count) earlier=\(taskWindow?.hasEarlier ?? true) more=\(taskWindow?.hasMore ?? true)")
            return false
        }
        let noOp = taskWindow?.items.contains(where: { $0.id == drag.payload.taskId }) == true &&
            BoardDragPreviewGeometry.isNoOp(sourceColumn: drag.payload.sourceColumnId,
            destinationColumn: column.id, sourceID: drag.payload.taskId,
            ids: tasks.map(\.id), slot: slot)
        guard
            canAcceptMacDrop(drag.payload),
            withMacDropTransaction({
                macDropState.claim(dragID: drag.id)
            })
        else {
            KanbanDropDiagnostics.record(
                "swiftui.performDrop.deduplicatedOrRejected",
                trace: drag.trace
            )
            return macDropState.didCommit(dragID: drag.id)
        }

        let didMove = withMacDropTransaction {
            noOp || handleDrop(
                [drag.payload],
                beforeTaskId: slot.beforeID,
                dropTrace: drag.trace
            )
        }
        withMacDropTransaction {
            macDropState.finishPerform(
                dragID: drag.id,
                didMove: didMove,
                destinationColumnID: column.id
            )
        }
        KanbanDropDiagnostics.record(
            didMove
                ? "swiftui.performDrop.accepted"
                : "swiftui.performDrop.rejected",
            trace: drag.trace
        )
        return didMove
    }

    private func completeMacDropTransfer(_ drag: KanbanTaskMacDrag) {
        KanbanDropDiagnostics.record(
            "swiftui.transfer.completed",
            trace: drag.trace
        )
        withMacDropTransaction {
            macDropState.completeTransfer(dragID: drag.id)
        }
    }

    private func withMacDropTransaction<Result>(
        _ updates: () -> Result
    ) -> Result {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        return withTransaction(transaction, updates)
    }

    @ViewBuilder
    private var macDragGhostOverlay: some View {
        #if os(macOS)
        GeometryReader { proxy in
            if
                let drag = macDropState.acceptableDrag,
                let target = macDropState.visualTarget,
                target.columnID == column.id,
                let image = drag.previewImage
            {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: drag.cardSize.width, height: drag.cardSize.height)
                    .opacity(0.88)
                    .scaleEffect(0.97)
                .shadow(
                    color: Color.black.opacity(0.24),
                    radius: 14,
                    y: 7
                )
                .position(
                    x: proxy.size.width / 2,
                    y: min(
                        max(target.location.y, 80),
                        max(80, proxy.size.height - 80)
                    )
                )
                .accessibilityHidden(true)
            }
        }
        .allowsHitTesting(false)
        #endif
    }

    private func handleDrop(
        _ dropped: [KanbanTaskDragPayload],
        beforeTaskId requestedBeforeTaskId: Int?,
        dropTrace: KanbanDropTrace? = nil
    ) -> Bool {
        guard
            let payload = dropped.first,
            TaskDropPolicy.accepts(
                payload: payload,
                destinationBoardID: column.boardId,
                selectedWorkspaceID: store.selectedWorkspaceId,
                availableTaskIDs: Set(viewport?.columns.flatMap { viewport?.items(in: $0.id).map(\.id) ?? [] } ?? [])
            )
        else {
            return false
        }

        return viewport?.move(taskID: payload.taskId, to: column.id, beforeID: requestedBeforeTaskId) == true
    }

    @ViewBuilder
    private var taskWindowStatus: some View {
        if let window = taskWindow {
            if let message = window.errorMessage {
                HStack {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                    Button("Try again") { Task { await window.refresh() } }
                        .disabled(viewport?.isSaving == true)
                }
                .padding(.horizontal)
            }
        }
    }
}

enum TaskDropGeometry {
    static func beforeTaskID(
        taskIDs: [Int],
        frames: [Int: CGRect],
        dropY: CGFloat
    ) -> Int? {
        taskIDs.first { taskID in
            guard let frame = frames[taskID] else { return false }
            return dropY < frame.midY
        }
    }
}

struct TaskDropNeighbors: Equatable {
    var beforeTaskID: Int?
    var afterTaskID: Int?
}

enum TaskDropPolicy {
    static func accepts(
        payload: KanbanTaskDragPayload,
        destinationBoardID: Int,
        selectedWorkspaceID: Int?,
        availableTaskIDs: Set<Int>
    ) -> Bool {
        payload.boardId == destinationBoardID &&
            (payload.workspaceId == nil || payload.workspaceId == selectedWorkspaceID) &&
            availableTaskIDs.contains(payload.taskId)
    }

    static func neighbors(
        draggedTaskID: Int,
        requestedBeforeTaskID: Int?,
        destinationTaskIDs: [Int]
    ) -> TaskDropNeighbors {
        let remainingTaskIDs = destinationTaskIDs.filter { $0 != draggedTaskID }
        let beforeTaskID: Int?

        if requestedBeforeTaskID == draggedTaskID {
            if let draggedIndex = destinationTaskIDs.firstIndex(of: draggedTaskID) {
                beforeTaskID = destinationTaskIDs
                    .dropFirst(draggedIndex + 1)
                    .first(where: { $0 != draggedTaskID })
            } else {
                beforeTaskID = remainingTaskIDs.first
            }
        } else {
            beforeTaskID = requestedBeforeTaskID
        }

        let afterTaskID: Int?
        if let beforeTaskID,
           let beforeIndex = remainingTaskIDs.firstIndex(of: beforeTaskID),
           beforeIndex > remainingTaskIDs.startIndex {
            afterTaskID = remainingTaskIDs[remainingTaskIDs.index(before: beforeIndex)]
        } else if beforeTaskID == nil {
            afterTaskID = remainingTaskIDs.last
        } else {
            afterTaskID = nil
        }

        return TaskDropNeighbors(
            beforeTaskID: beforeTaskID,
            afterTaskID: afterTaskID
        )
    }
}

struct KanbanTaskMacDrag: Equatable {
    var id: UUID
    var payload: KanbanTaskDragPayload
    var trace: KanbanDropTrace
    var cardSize: CGSize = .zero
    #if os(macOS)
    var previewImage: NSImage?
    #endif
}

struct KanbanTaskMacDropTarget: Equatable {
    var columnID: Int
    var beforeTaskID: Int?
    var location: CGPoint

    init(
        columnID: Int,
        beforeTaskID: Int?,
        location: CGPoint = .zero
    ) {
        self.columnID = columnID
        self.beforeTaskID = beforeTaskID
        self.location = location
    }
}

private struct KanbanTaskMacPendingRender {
    var trace: KanbanDropTrace
    var destinationColumnID: Int
}

struct KanbanTaskMacDropState {
    private(set) var activeDrag: KanbanTaskMacDrag?
    private(set) var visualTarget: KanbanTaskMacDropTarget?
    private var handledDragID: UUID?
    private var handledDidMove: Bool?
    private var pendingRenders: [Int: KanbanTaskMacPendingRender] = [:]

    #if os(macOS)
    mutating func setPreviewImage(_ image: NSImage?, for payload: KanbanTaskDragPayload) {
        guard activeDrag?.payload == payload else { return }
        activeDrag?.previewImage = image
    }
    #endif

    var acceptableDrag: KanbanTaskMacDrag? {
        guard
            let activeDrag,
            handledDragID != activeDrag.id
        else {
            return nil
        }
        return activeDrag
    }

    mutating func beginDrag(
        _ payload: KanbanTaskDragPayload,
        trace: KanbanDropTrace,
        cardSize: CGSize = .zero
    ) {
        activeDrag = KanbanTaskMacDrag(
            id: UUID(),
            payload: payload,
            trace: trace,
            cardSize: cardSize
        )
        visualTarget = nil
        handledDragID = nil
        handledDidMove = nil
    }

    mutating func updateTarget(
        dragID: UUID,
        target: KanbanTaskMacDropTarget
    ) -> Bool {
        guard
            acceptableDrag?.id == dragID
        else {
            return false
        }
        visualTarget = target
        return true
    }

    mutating func clearTarget(columnID: Int) {
        guard
            visualTarget?.columnID == columnID
        else {
            return
        }
        visualTarget = nil
    }

    mutating func clearVisualTarget(dragID: UUID) {
        guard activeDrag?.id == dragID else {
            return
        }
        visualTarget = nil
    }

    mutating func claim(dragID: UUID) -> Bool {
        guard
            activeDrag?.id == dragID,
            handledDragID != dragID
        else {
            return false
        }
        handledDragID = dragID
        handledDidMove = nil
        visualTarget = nil
        return true
    }

    mutating func finishPerform(
        dragID: UUID,
        didMove: Bool,
        destinationColumnID: Int
    ) {
        guard
            handledDragID == dragID,
            let activeDrag,
            activeDrag.id == dragID
        else {
            return
        }
        handledDidMove = didMove
        if didMove {
            pendingRenders[activeDrag.payload.taskId] =
                KanbanTaskMacPendingRender(
                    trace: activeDrag.trace,
                    destinationColumnID: destinationColumnID
                )
        }
    }

    func didCommit(dragID: UUID) -> Bool {
        handledDragID == dragID && handledDidMove == true
    }

    mutating func completeTransfer(dragID: UUID) {
        guard
            activeDrag?.id == dragID
        else {
            return
        }
        activeDrag = nil
        visualTarget = nil
    }

    mutating func takeRenderTrace(
        taskID: Int,
        columnID: Int
    ) -> KanbanDropTrace? {
        guard
            let pendingRender = pendingRenders[taskID],
            pendingRender.destinationColumnID == columnID
        else {
            return nil
        }
        pendingRenders[taskID] = nil
        return pendingRender.trace
    }
}

private struct KanbanTaskMacColumnDropDelegate: DropDelegate {
    var activeDrag: () -> KanbanTaskMacDrag?
    var canAccept: (KanbanTaskDragPayload) -> Bool
    var beforeTaskID: (CGPoint) -> Int?
    var updateTarget: (KanbanTaskMacDrag, Int?, CGPoint) -> Bool
    var clearTarget: () -> Void
    var performMove: (KanbanTaskMacDrag, Int?) -> Bool
    var completeTransfer: (KanbanTaskMacDrag) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard
            info.hasItemsConforming(to: [.kanbanTaskDragPayload]),
            let drag = activeDrag()
        else {
            return false
        }
        let accepted = canAccept(drag.payload)
        KanbanDropDiagnostics.record(
            accepted
                ? "swiftui.destination.candidate"
                : "swiftui.destination.rejected",
            trace: drag.trace
        )
        return accepted
    }

    func dropEntered(info: DropInfo) {
        _ = updateDropTarget(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard updateDropTarget(info: info) else {
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if let drag = activeDrag() {
            KanbanDropDiagnostics.record(
                "swiftui.destination.exited",
                trace: drag.trace
            )
        }
        clearTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        guard
            let drag = activeDrag(),
            canAccept(drag.payload),
            let provider = info.itemProviders(
                for: [.kanbanTaskDragPayload]
            ).first
        else {
            clearTarget()
            return false
        }

        KanbanDropDiagnostics.record(
            "swiftui.performDrop.entered",
            trace: drag.trace
        )

        // SwiftUI/AppKit keeps the drag operation open until the item provider
        // is consumed. Begin loading synchronously in performDrop, then apply
        // the already-validated local move without waiting for that callback.
        KanbanTaskMacDragProvider.beginLoading(
            provider,
            expectedDrag: drag
        ) {
            completeTransfer(drag)
        }
        let didMove = performMove(drag, beforeTaskID(info.location))
        clearTarget()
        return didMove
    }

    @discardableResult
    private func updateDropTarget(info: DropInfo) -> Bool {
        guard
            info.hasItemsConforming(to: [.kanbanTaskDragPayload]),
            let drag = activeDrag(),
            canAccept(drag.payload)
        else {
            clearTarget()
            return false
        }
        return updateTarget(
            drag,
            beforeTaskID(info.location),
            info.location
        )
    }
}

enum KanbanTaskMacDragProvider {
    static func make(for payload: KanbanTaskDragPayload) -> NSItemProvider {
        let provider = NSItemProvider()
        guard
            let payloadData = try? JSONEncoder().encode(payload)
        else {
            return provider
        }
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.kanbanTaskDragPayload.identifier,
            visibility: .ownProcess
        ) { completion in
            completion(payloadData, nil)
            return nil
        }
        return provider
    }

    static func beginLoading(
        _ provider: NSItemProvider,
        expectedDrag: KanbanTaskMacDrag,
        completion: @escaping @MainActor () -> Void
    ) {
        let loadStartUptime = ProcessInfo.processInfo.systemUptime
        KanbanDropDiagnostics.record(
            "swiftui.providerLoad.started",
            trace: expectedDrag.trace
        )
        provider.loadDataRepresentation(
            forTypeIdentifier: UTType.kanbanTaskDragPayload.identifier
        ) { data, error in
            let rawCallbackUptime = ProcessInfo.processInfo.systemUptime
            let decodedPayload = data.flatMap {
                try? JSONDecoder().decode(
                    KanbanTaskDragPayload.self,
                    from: $0
                )
            }
            let didValidate =
                error == nil && decodedPayload == expectedDrag.payload
            Task { @MainActor in
                let mainActorResumeUptime =
                    ProcessInfo.processInfo.systemUptime
                let rawDeliveryMilliseconds =
                    (rawCallbackUptime - loadStartUptime) * 1_000
                let mainActorHopMilliseconds =
                    (mainActorResumeUptime - rawCallbackUptime) * 1_000
                KanbanDropDiagnostics.record(
                    didValidate
                        ? "swiftui.providerLoad.completed"
                        : "swiftui.providerLoad.failed",
                    trace: expectedDrag.trace,
                    details: String(
                        format: "rawDeliveryMs=%.3f mainActorHopMs=%.3f",
                        rawDeliveryMilliseconds,
                        mainActorHopMilliseconds
                    )
                )
                completion()
            }
        }
    }
}

private struct TaskDropFramePreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct TaskInsertionDropIndicator: View {
    var isTargeted: Bool

    var body: some View {
        ZStack {
            if isTargeted {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(height: 3)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 18)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
private struct TaskInsertionDropOverlay: View {
    var onDrop: ([KanbanTaskDragPayload]) -> Bool
    @State private var isTargeted = false

    var body: some View {
        ZStack {
            if isTargeted {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(height: 3)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 18)
        .contentShape(Rectangle())
        .kanbanTaskDropTarget(isTargeted: $isTargeted) { dropped in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            return withTransaction(transaction) {
                isTargeted = false
                return onDrop(dropped)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct EmptyColumnTaskDropTarget: View {
    var externallyTargeted: Bool? = nil
    var onDrop: ([KanbanTaskDragPayload]) -> Bool
    @State private var isTargeted = false

    private var showsTargetedState: Bool {
        externallyTargeted ?? isTargeted
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(showsTargetedState ? Color.accentColor.opacity(0.08) : Color.clear)
            .overlay {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(
                            showsTargetedState ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.20),
                            style: StrokeStyle(lineWidth: showsTargetedState ? 2 : 1, dash: [5, 5])
                        )

                    Label("Drop tasks here", systemImage: "arrow.down.to.line")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(showsTargetedState ? Color.accentColor : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .contentShape(Rectangle())
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct BoardEditorSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Board
    @State private var isSaving = false
    @State private var writeError: String?
    let account: UInt
    let workspace: Int
    let isNewPresentation: Bool

    init(board: Board, account: UInt, workspace: Int) {
        _draft = State(initialValue: board)
        self.account = account; self.workspace = workspace; isNewPresentation = board.id == 0
    }

    var body: some View {
        NavigationStack {
            editorContent
            .navigationTitle(isNewPresentation ? "New Board" : "Edit Board")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) {
                        if isSaving {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Saving…")
                            }
                        } else {
                            Text("Save")
                        }
                    }
                    .disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        (store.usesBoundedDiscoveryCatalogs && (store.selectedWorkspaceId != workspace || !store.canWriteDiscovery(kind: .board, id: draft.id, account: account))))
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .ktAdaptiveSheetSizing(
            minimumWidth: 460,
            idealWidth: 560,
            maximumWidth: 700,
            minimumHeight: 360,
            idealHeight: 480,
            maximumHeight: 720
        )
    }

    @ViewBuilder
    private var editorContent: some View {
        #if os(macOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                KTDesktopSectionSurface {
                    Text("Board")
                        .font(.headline)
                    TextField("Name", text: $draft.name)
                    TextField("Description", text: Binding($draft.notes, replacingNilWith: ""), axis: .vertical)
                        .lineLimit(3...8)
                    writeStatus
                }

                if draft.id != 0 {
                    KTDesktopSectionSurface {
                        Button("Delete board", role: .destructive, action: remove)
                        .disabled(isSaving || (store.usesBoundedDiscoveryCatalogs && !store.canWriteDiscovery(kind: .board, id: draft.id, account: account)))
                    }
                }
            }
            .frame(maxWidth: 620)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Color.ktGroupedBackground)
        #else
        Form {
            Section("Board") {
                TextField("Name", text: $draft.name)
                TextField("Description", text: Binding($draft.notes, replacingNilWith: ""), axis: .vertical)
                    .lineLimit(3...6)
                writeStatus
            }
            if draft.id != 0 {
                Section {
                    Button("Delete board", role: .destructive, action: remove)
                    .disabled(isSaving || (store.usesBoundedDiscoveryCatalogs && !store.canWriteDiscovery(kind: .board, id: draft.id, account: account)))
                }
            }
        }
        #endif
    }

    @ViewBuilder private var writeStatus: some View {
        if let message = writeStatusMessage {
            Text(message).foregroundStyle(.orange)
            if store.usesBoundedDiscoveryCatalogs, draft.id > 0 {
                Button("Recheck existing board") {
                    let id = draft.id
                    Task {
                        if await store.recheckDiscoveryWrite(kind: .board, id: id, account: account, workspace: workspace) { writeError = nil }
                    }
                }.frame(minHeight: 44).disabled(isSaving)
            }
        }
    }

    private var writeStatusMessage: String? {
        writeError ?? (store.discoveryWriteNeedsRefresh(kind: .board, id: draft.id, account: account)
            ? "The previous write was not confirmed. Recheck existing metadata; do not repeat an unconfirmed create." : nil)
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        let submitted = draft

        Task {
            guard store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { isSaving = false; return }
            let didSave: Bool
            var receipt: Board?
            if store.usesBoundedDiscoveryCatalogs {
                receipt = await store.saveDiscoveredBoard(submitted, account: account, workspace: workspace)
                didSave = receipt != nil
            } else { didSave = await store.saveBoard(submitted) }
            guard store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { isSaving = false; return }
            isSaving = false
            if didSave, DiscoveryEditorDraft.sameBoard(draft, submitted) { dismiss() }
            else if let receipt { draft.id = receipt.id; draft.workspaceId = receipt.workspaceId }
            else if !didSave { writeError = store.errorMessage ?? "The board could not be saved. Your draft is retained." }
        }
    }

    private func remove() {
        guard !isSaving else { return }
        isSaving = true
        let submitted = draft
        Task {
            guard store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { isSaving = false; return }
            let didRemove: Bool
            if store.usesBoundedDiscoveryCatalogs { didRemove = await store.deleteDiscoveredBoard(submitted, account: account, workspace: workspace) }
            else { await store.deleteBoard(submitted); didRemove = true }
            guard store.accountSessionGeneration == account, store.selectedWorkspaceId == workspace else { isSaving = false; return }
            isSaving = false
            if didRemove, DiscoveryEditorDraft.sameBoard(draft, submitted) { dismiss() }
            else if !didRemove { writeError = store.errorMessage ?? "The board could not be deleted." }
        }
    }
}

private struct ColumnManagerSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var boardId: Int
    var onOrderSaved: @MainActor (Int?, Int?) async -> Void
    @State private var name = ""
    @State private var hasTaskLimit = false
    @State private var limit = 10
    @State private var order: [KanbanColumn] = []
    @State private var editingColumn: KanbanColumn?
    @State private var pendingDeleteColumn: KanbanColumn?
    @State private var pendingOrderDiscard: ColumnOrderDiscardRequest?
    @State private var isSavingOrder = false
    @State private var isColumnOrderLoaded = false
    @State private var columnWindow: ConfiguredColumnWindow?

    private var hasOrderDraft: Bool {
        ColumnOrderDismissalPolicy.hasDraft(isLoaded: isColumnOrderLoaded,
            currentIDs: columnWindow?.items.map(\.id), desiredIDs: order.map(\.id))
    }
    private var canEditColumns: Bool { columnWindow?.canWrite == true && !isSavingOrder && !hasOrderDraft }

    var body: some View {
        NavigationStack {
            managerContent
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .navigationTitle("Columns")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: requestClose)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isSavingOrder)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            guard !isSavingOrder, let columnWindow, columnWindow.canWrite,
                                  let moves = try? ColumnOrderPlanner.intents(current: columnWindow.items.map(\.id),
                                      desired: order.map(\.id)), !moves.isEmpty else { return }
                            let originalFirst = columnWindow.items.first?.id
                            let desiredFirst = order.first?.id
                            let account = store.accountSessionGeneration
                            let workspace = store.selectedWorkspaceId
                            let isCurrent = {
                                self.columnWindow === columnWindow && store.accountSessionGeneration == account
                                    && store.selectedWorkspaceId == workspace
                            }
                            isSavingOrder = true
                            let saved = await columnWindow.saveOrderForDismissal(moves)
                            guard isCurrent() else { return }
                            if saved {
                                await onOrderSaved(originalFirst, desiredFirst)
                                guard isCurrent() else { return }
                                dismiss() // Keep the submitted rows and saving state through dismissal.
                            } else {
                                if columnWindow.collectionVersion == nil { order = [] }
                                isSavingOrder = false
                            }
                        }
                    } label: {
                        if isSavingOrder {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Saving...")
                            }
                        } else {
                            Text("Save Order")
                        }
                    }
                    .disabled(
                        !isColumnOrderLoaded || columnWindow?.canWrite != true ||
                        isSavingOrder ||
                        !hasOrderDraft
                    )
                }
            }
            .task(id: "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(boardId)") {
                columnWindow?.close()
                isColumnOrderLoaded = false
                order = []
                editingColumn = nil
                pendingDeleteColumn = nil
                pendingOrderDiscard = nil
                isSavingOrder = false
                columnWindow = store.makeConfiguredColumnWindow(boardId: boardId)
                await readColumns(.refresh)
            }
            .onDisappear { columnWindow?.close() }
            .sheet(item: $editingColumn) { column in
                ColumnEditSheet(column: column, isSaving: isSavingOrder,
                    canWrite: columnWindow?.canWrite == true, errorMessage: columnWindow?.errorMessage) { updated in
                    Task {
                        if await saveColumnMutation(.write(updated)) { editingColumn = nil }
                    }
                }
                .ktAdaptiveSheetSizing(
                    minimumWidth: 440,
                    idealWidth: 520,
                    maximumWidth: 660,
                    minimumHeight: 320,
                    idealHeight: 420,
                    maximumHeight: 620
                )
            }
            .alert(
                "Delete column?",
                isPresented: Binding(
                    get: { pendingDeleteColumn != nil },
                    set: { if !$0 { pendingDeleteColumn = nil } }
                ),
                presenting: pendingDeleteColumn
            ) { column in
                Button("Delete \(column.columnName)", role: .destructive) {
                    Task {
                        _ = await saveColumnMutation(.remove(column.id))
                        pendingDeleteColumn = nil
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingDeleteColumn = nil
                }
            } message: { column in
                Text("This permanently deletes \(column.columnName) and its tasks. This action cannot be undone.")
            }
        }
        .alert("Discard column order changes?", isPresented: Binding(
            get: { pendingOrderDiscard != nil },
            set: { if !$0 { pendingOrderDiscard = nil } }
        ), presenting: pendingOrderDiscard) { request in
            Button("Discard Changes", role: .destructive) {
                guard !isSavingOrder else { return }
                pendingOrderDiscard = nil
                order = columnWindow?.items ?? []
                if request == .closeSheet { dismiss() }
            }
            Button("Keep Editing", role: .cancel) { pendingOrderDiscard = nil }
        } message: { _ in
            Text("Your new column order hasn't been saved. Discarding keeps the last saved order.")
        }
        .interactiveDismissDisabled(hasOrderDraft || isSavingOrder)
        .background(SheetDismissAttemptObserver(isEnabled: hasOrderDraft && !isSavingOrder,
            onAttempt: requestClose))
        .ktAdaptiveSheetSizing(
            minimumWidth: 560,
            idealWidth: 720,
            maximumWidth: 900,
            minimumHeight: 520,
            idealHeight: 720,
            maximumHeight: 980
        )
    }

    @ViewBuilder
    private var managerContent: some View {
        #if os(macOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                KTDesktopSectionSurface {
                    newColumnContent
                }

                KTDesktopSectionSurface {
                    Text("Columns")
                        .font(.headline)
                    managedColumns
                    columnNavigation
                }
            }
            .frame(maxWidth: 780)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Color.ktGroupedBackground)
        #else
        List {
            Section("New column") {
                newColumnContent
            }
            Section("Columns") {
                managedColumns
                columnNavigation
            }
        }
        #endif
    }

    @ViewBuilder
    private var managedColumns: some View {
        if !order.isEmpty {
            columnRows
        } else if columnWindow?.errorMessage == nil || columnWindow?.isBusy == true {
            if !isColumnOrderLoaded || columnWindow?.isBusy == true {
                ProgressView("Loading columns")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            } else {
                ContentUnavailableView("No columns", systemImage: "rectangle.split.3x1",
                    description: Text("Add the first column for this board."))
            }
        }
    }

    @ViewBuilder
    private var newColumnContent: some View {
        TextField("Column name", text: $name)
        ColumnLimitControl(hasTaskLimit: $hasTaskLimit, limit: $limit)
        Button("Add column") {
            let column = KanbanColumn(id: 0, boardId: boardId, columnName: name, position: order.count, maxTaskLimit: hasTaskLimit ? limit : 0, width: 260, colorHex: "#0C66E4", isArchive: false, isCompleted: false, isFuture: false)
            Task {
                if await saveColumnMutation(.write(column)) {
                    name = ""
                    hasTaskLimit = false
                    limit = 10
                }
            }
        }
        .disabled(!canEditColumns || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var columnRows: some View {
        ForEach(order) { column in
            ColumnManagementRow(
                column: column,
                editsDisabled: !canEditColumns,
                moveUpDisabled: columnWindow?.canWrite != true || isSavingOrder || order.first?.id == column.id,
                moveDownDisabled: columnWindow?.canWrite != true || isSavingOrder || order.last?.id == column.id,
                edit: { editingColumn = column },
                moveUp: { move(column, by: -1) },
                moveDown: { move(column, by: 1) },
                delete: { pendingDeleteColumn = column }
            )
        }
        .onMove { source, destination in
            guard columnWindow?.canWrite == true, !isSavingOrder else { return }
            order.move(fromOffsets: source, toOffset: destination)
        }
        .moveDisabled(!isSavingOrder && columnWindow?.canWrite != true)
        .disabled(isSavingOrder)
    }

    private enum ColumnRead { case refresh, next, previous }

    @ViewBuilder
    private var columnNavigation: some View {
        if columnWindow?.hasEarlier == true {
            Button("Earlier columns") { Task { await readColumns(.previous) } }
                .disabled(!canEditColumns)
        }
        if columnWindow?.hasMore == true {
            Button("More columns") { Task { await readColumns(.next) } }
                .disabled(!canEditColumns)
        }
        if let message = columnWindow?.errorMessage {
            Text(message).foregroundStyle(.secondary)
            Button("Try again") { Task { await readColumns(.refresh) } }
                .disabled(isSavingOrder || hasOrderDraft || columnWindow?.isBusy == true)
        }
        if hasOrderDraft {
            Button("Discard order changes") { pendingOrderDiscard = .resetOrder }
                .disabled(isSavingOrder)
        }
    }

    private func readColumns(_ direction: ColumnRead) async {
        guard let columnWindow else { return }
        switch direction {
        case .refresh: await columnWindow.refresh()
        case .next: await columnWindow.next()
        case .previous: await columnWindow.previous()
        }
        guard self.columnWindow === columnWindow else { return }
        order = columnWindow.items
        isColumnOrderLoaded = columnWindow.collectionVersion != nil
    }

    private func saveColumnMutation(_ mutation: ConfiguredColumnWindow.Mutation) async -> Bool {
        guard let columnWindow, !isSavingOrder else { return false }
        isSavingOrder = true
        let saved = await columnWindow.save(mutation)
        guard self.columnWindow === columnWindow else { return false }
        isSavingOrder = false
        if saved { order = columnWindow.items }
        if columnWindow.collectionVersion == nil {
            order = []
            editingColumn = nil
            pendingDeleteColumn = nil
        }
        return saved
    }

    private func move(_ column: KanbanColumn, by offset: Int) {
        guard let index = order.firstIndex(where: { $0.id == column.id }) else { return }
        let next = index + offset
        guard order.indices.contains(next) else { return }
        order.swapAt(index, next)
    }

    private func requestClose() {
        switch ColumnOrderDismissalPolicy.decision(hasDraft: hasOrderDraft, isSaving: isSavingOrder) {
        case .dismiss: dismiss()
        case .confirmDiscard: pendingOrderDiscard = .closeSheet
        case .blocked: break
        }
    }
}

private struct ColumnEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    var column: KanbanColumn
    var isSaving: Bool
    var canWrite: Bool
    var errorMessage: String?
    var onSave: (KanbanColumn) -> Void
    @State private var name: String
    @State private var hasTaskLimit: Bool
    @State private var limit: Int

    init(column: KanbanColumn, isSaving: Bool = false, canWrite: Bool = true, errorMessage: String? = nil,
         onSave: @escaping (KanbanColumn) -> Void) {
        self.column = column
        self.isSaving = isSaving
        self.canWrite = canWrite
        self.errorMessage = errorMessage
        self.onSave = onSave
        _name = State(initialValue: column.columnName)
        let draft = ColumnTaskLimitDraft(savedLimit: column.maxTaskLimit)
        _hasTaskLimit = State(initialValue: draft.hasTaskLimit)
        _limit = State(initialValue: draft.limit)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var nextLimit: Int {
        hasTaskLimit ? limit : 0
    }

    private var canSave: Bool {
        !trimmedName.isEmpty &&
        (trimmedName != column.columnName || nextLimit != column.maxTaskLimit)
    }

    var body: some View {
        NavigationStack {
            Group {
                #if os(macOS)
                ScrollView {
                    KTDesktopSectionSurface {
                        Text("Column")
                            .font(.headline)
                        TextField("Column name", text: $name)
                        ColumnLimitControl(hasTaskLimit: $hasTaskLimit, limit: $limit)
                        if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: 560)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
                .background(Color.ktGroupedBackground)
                #else
                Form {
                    Section("Column") {
                        TextField("Column name", text: $name)
                        ColumnLimitControl(hasTaskLimit: $hasTaskLimit, limit: $limit)
                        if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
                    }
                }
                #endif
            }
            .navigationTitle("Edit Column")
            .ktInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var updated = column
                        updated.columnName = trimmedName
                        updated.maxTaskLimit = nextLimit
                        onSave(updated)
                    }
                    .disabled(!canSave || !canWrite || isSaving)
                }
            }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 440,
            idealWidth: 520,
            maximumWidth: 660,
            minimumHeight: 320,
            idealHeight: 420,
            maximumHeight: 620
        )
        .presentationDetents([.medium])
    }
}

struct MoveTaskSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var task: KanbanTask
    @State private var window: ConfiguredColumnWindow?
    @State private var isSaving = false
    @State private var failureMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if window?.hasEarlier == true {
                    Button("Earlier columns") { Task { await window?.previous() } }
                        .disabled(isSaving || window?.isBusy == true)
                }
                ForEach(window?.items ?? []) { column in
                    Button {
                        Task { await move(to: column) }
                    } label: {
                        HStack {
                            Text(column.columnName)
                            Spacer()
                            if task.category == column.columnName {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(isSaving || window?.canWrite != true)
                }
                if window?.hasMore == true {
                    Button("More columns") { Task { await window?.next() } }
                        .disabled(isSaving || window?.isBusy == true)
                }
                if let message = failureMessage ?? window?.errorMessage {
                    Text(message).foregroundStyle(.secondary)
                }
                if window?.needsRefresh == true {
                    Button("Try again") {
                        Task {
                            failureMessage = nil
                            await window?.refresh()
                        }
                    }
                    .disabled(isSaving || window?.isBusy == true)
                }
                if window?.isBusy == true && window?.items.isEmpty != false {
                    ProgressView("Loading columns")
                }
                if window?.items.isEmpty == true && window?.isBusy == false && window?.needsRefresh == false {
                    Text("No columns yet. Add a column before moving this task.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Move Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
            }
            .task(id: "\(store.accountSessionGeneration):\(store.selectedWorkspaceId):\(store.isSignedIn):\(task.boardId)") {
                window?.close()
                failureMessage = nil
                let ownedWindow = store.makeConfiguredColumnWindow(boardId: task.boardId)
                window = ownedWindow
                await ownedWindow.refresh()
            }
            .onDisappear { window?.close() }
        }
        .interactiveDismissDisabled(isSaving)
        .ktAdaptiveSheetSizing(
            minimumWidth: 420,
            idealWidth: 500,
            maximumWidth: 640,
            minimumHeight: 360,
            idealHeight: 520,
            maximumHeight: 760
        )
    }

    private func move(to column: KanbanColumn) async {
        guard !isSaving, let ownedWindow = window else { return }
        isSaving = true
        failureMessage = nil
        defer { isSaving = false }
        let saved = await store.moveTask(task, to: column, from: ownedWindow)
        guard window === ownedWindow else { return }
        if saved {
            dismiss()
        } else {
            ownedWindow.requireRefresh()
            failureMessage = store.errorMessage ?? "This board changed. Refresh the columns and try again."
        }
    }
}

private extension View {
    @ViewBuilder
    func kanbanTaskDropTarget(
        isTargeted: Binding<Bool>,
        action: @escaping ([KanbanTaskDragPayload]) -> Bool
    ) -> some View {
        #if os(macOS)
        self
        #else
        dropDestination(for: KanbanTaskDragPayload.self) { dropped, _ in
            action(dropped)
        } isTargeted: { targeted in
            isTargeted.wrappedValue = targeted
        }
        #endif
    }
}

extension Binding where Value == String {
    init(_ source: Binding<String?>, replacingNilWith fallback: String) {
        self.init(
            get: { source.wrappedValue ?? fallback },
            set: { source.wrappedValue = $0 }
        )
    }
}
