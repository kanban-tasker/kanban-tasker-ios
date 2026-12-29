import SwiftUI
import PhotosUI
import QuickLook
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum TaskEditorPrimaryField: Hashable {
    case title
    case description
}

struct TaskEditorDesktopLayoutPolicy: Equatable, Sendable {
    static func showsWorkspaceContext(editorUsesSelectedWorkspace: Bool) -> Bool {
        !editorUsesSelectedWorkspace
    }
}

enum TaskEditorOpenIdentityPolicy {
    static func retireDestructiveActions(previous: UUID?, current: UUID?,
        pending: inout TaskEditorDestructiveAction?, active: inout TaskEditorDestructiveAction?) -> Bool {
        guard previous != current else { return false }
        pending = nil
        active = nil
        return true
    }
}

private enum TaskEditorCatalogPicker: String, Identifiable {
    case board, column, list
    var id: String { rawValue }
}

struct TaskEditorView: View {
    private static let activityComposerScrollID = "task-activity-composer"
    private let presentationMode: TaskEditorPresentationMode

    @Environment(WorkspaceStore.self) private var store
    @Environment(BillingStore.self) private var billing
    @Environment(SubscriptionPresentationCoordinator.self) private var subscriptionPresentation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    @State private var draft = KanbanTask.blank(boardId: 0, columnName: "Open")
    @State private var steps: [TaskStep] = []
    @State private var newStepTitle = ""
    @State private var selectedTags: [String] = []
    @State private var selectedTagLimitMessage: String?
    @State private var isCreateTagPresented = false
    @State private var isTagPickerPresented = false
    @State private var isTagManagerPresented = false
    @State private var isStepReorderPresented = false
    @State private var pendingDestructiveAction: TaskEditorDestructiveAction?
    @State private var targetListId = 0
    @State private var catalogPicker: TaskEditorCatalogPicker?
    @State private var listCopyMessage: String?
    @State private var isFileImporterPresented = false
    @State private var isPhotoPickerPresented = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var previewFile: AttachmentPreviewFile?
    @State private var shareItem: AttachmentPreviewFile?
    @State private var pendingDeleteAttachment: TaskAttachment?
    @State private var preparingAttachmentActionId: Int?
    @State private var attachmentActionIdentity = UUID()
    @State private var attachmentPickerOwner: String?
    @State private var attachmentPickerIntent = UUID()
    @State private var isSavingTask = false
    @State private var isRetryingWorkspaceAccess = false
    @State private var destructiveActionInProgress: TaskEditorDestructiveAction?
    @State private var saveErrorMessage: String?
    @State private var isReconcilingTaskSave = false
    @State private var activityDraft = ""
    @State private var editingActivityId: Int?
    @State private var isActivityBusy = false
    @State private var pendingDeleteActivity: TaskActivityEntry?
    @State private var activityLocalErrorMessage: String?
    @State private var activityComposerWindowFrame: CGRect = .null
    @FocusState private var isNewStepComposerFocused: Bool
    @FocusState private var isActivityComposerFocused: Bool
    @FocusState private var focusedPrimaryField: TaskEditorPrimaryField?

    init(presentationMode: TaskEditorPresentationMode) {
        self.presentationMode = presentationMode
    }

    private var editorBoards: [Board] {
        let boards = store.editorBoards
        guard !boards.isEmpty else {
            return [Board(
                id: draft.boardId,
                workspaceId: store.selectedTaskWorkspaceId,
                workspaceName: store.editorWorkspaceName,
                name: draft.boardName ?? "Current board",
                notes: nil,
                description: nil,
                createdAt: nil,
                archivedAt: nil,
                tasks: nil
            )]
        }
        return boards
    }

    private var columns: [KanbanColumn] {
        let columns = store.editorColumnsByBoard[draft.boardId] ?? []
        guard !columns.isEmpty else {
            return [
                KanbanColumn(
                    id: 0,
                    boardId: draft.boardId,
                    columnName: draft.columnName ?? draft.category,
                    position: 0,
                    maxTaskLimit: 0,
                    width: nil,
                    colorHex: nil,
                    isArchive: false,
                    isCompleted: false,
                    isFuture: false
                )
            ]
        }
        return columns
    }

    private var completedSteps: Int {
        if store.usesBoundedEditorSteps { return store.stepCatalogViewport.completedCount ?? 0 }
        return steps.filter(\.isComplete).count
    }

    private var checklistCount: Int { store.usesBoundedEditorSteps ? store.stepCatalogViewport.totalCount ?? 0 : steps.count }
    private var checklistSummary: String {
        guard store.usesBoundedEditorSteps else { return "\(completedSteps)/\(checklistCount)" }
        guard let total = store.stepCatalogViewport.totalCount, let completed = store.stepCatalogViewport.completedCount else { return "—" }
        return "\(completed)/\(total)"
    }

    private var accessPolicy: TaskEditorAccessPolicy {
        TaskEditorAccessPolicy(
            workspace: store.hostedWorkspaceAccessResolution(
                billingIsEnabled: billing.isEnabled,
                billingAccess: billing.workspaceAccess,
                billingIssue: billing.billingAvailabilityIssue,
                accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
                billingRevision: billing.workspaceAccessRefreshRevision
            ).presentation,
            attachments: billing.attachmentsAccess
        )
    }

    private var canReorderSteps: Bool {
        if store.usesBoundedEditorSteps { return (store.stepCatalogViewport.totalCount ?? 0) > 1 }
        return draft.id > 0 && steps.count > 1 && steps.allSatisfy { $0.id > 0 }
    }

    private var reorderableSteps: [TaskStep] {
        steps.sorted { left, right in
            if left.position == right.position {
                return left.id < right.id
            }
            return left.position < right.position
        }
    }

    private func editorNavigationContent(scrollProxy: ScrollViewProxy) -> some View {
        editorContent
        .ktInteractiveKeyboardDismiss()
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard isActivityComposerFocused else { return }
            alignActivityComposer(with: scrollProxy, notification: notification, animated: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in
            guard isActivityComposerFocused else { return }
            alignActivityComposer(with: scrollProxy, notification: notification, animated: false)
        }
        #endif
        .navigationTitle(presentationMode.title)
        .ktInlineNavigationTitle()
        .safeAreaInset(edge: .bottom) {
            Group {
                if !platform.isDesktop && !isActivityComposerFocused {
                    bottomBar
                }
            }
            .transaction { transaction in
                transaction.animation = nil
            }
        }
        .background(activityKeyboardDismissInstaller)
        .disabled(isEditorBusy)
        .toolbar {
        #if os(iOS)
        ToolbarItemGroup(placement: .keyboard) {
            if isActivityComposerFocused {
                Spacer()
                Button("Done") {
                    dismissActivityKeyboard()
                }
            }
        }
        #else
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
                dismissActivityKeyboard()
                dismiss()
            }
            .disabled(isEditorBusy)
        }
        ToolbarItem(placement: .confirmationAction) {
            Button {
                save()
            } label: {
                if isEditorBusy {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(primaryBusyTitle)
                    }
                } else {
                    Text("Save")
                }
            }
            .disabled(!canSave)
        }
        if store.taskEditorSaveReceipt != nil {
            ToolbarItem(placement: .automatic) {
                Button("Check saved changes", action: reconcileSavedChanges)
                    .frame(minHeight: 44)
                    .disabled(isEditorBusy)
            }
        }
        #endif
        }
    }

    private func editorCatalogPresentations(scrollProxy: ScrollViewProxy) -> some View {
        editorNavigationContent(scrollProxy: scrollProxy)
        .sheet(isPresented: $isTagManagerPresented) {
            TagsView(usesEditorWorkspace: true, showsDoneButton: true)
                .ktAdaptiveSheetSizing()
        }
        .sheet(isPresented: $isCreateTagPresented) {
            Group {
                if !store.usesBoundedEditorCatalogs {
                    CreateTaskTagSheet { tag in addTag(tag.name) }
                } else {
                    EditorCreateTaskTagSheet { tag in addTag(tag.name) }
                }
            }
            .ktAdaptiveSheetSizing(
                minimumWidth: 480,
                idealWidth: 560,
                maximumWidth: 700,
                minimumHeight: 420,
                idealHeight: 540,
                maximumHeight: 760
            )
        }
        .sheet(isPresented: $isTagPickerPresented) {
            Group {
                if !store.usesBoundedEditorCatalogs {
                    TagCatalogPickerSheet(tags: store.editorTagCatalog, selectedTags: $selectedTags)
                } else {
                    EditorTagCatalogPickerSheet(selectedTags: $selectedTags)
                }
            }
            .ktAdaptiveSheetSizing()
        }
        .sheet(item: $catalogPicker) { picker in editorCatalogPicker(picker) }
        .onChange(of: store.editorCatalogViewport.hasLostAuthority) { _, lost in
            if lost { catalogPicker = nil; store.reconcileEditorCatalogAuthority() }
        }
        .onChange(of: store.editorTagCatalogViewport.hasLostAuthority) { _, lost in
            if lost { isTagPickerPresented = false; store.reconcileEditorCatalogAuthority() }
        }
        .onChange(of: store.editorTagCatalogViewport.contextIdentity) { old, new in
            if old != nil, old != new {
                isTagPickerPresented = false; isCreateTagPresented = false; isTagManagerPresented = false
            }
            if new != nil { refreshSelectedTagNames() }
        }
        .onChange(of: selectedTags.map { Data($0.utf8) }) {
            selectedTagLimitMessage = nil
            refreshSelectedTagNames()
        }
        .onChange(of: store.editorCatalogViewport.selectionOwner) { catalogPicker = nil }
        .onChange(of: store.editorCatalogViewport.lists.window?.totalCount) {
            selectInitialEditorListIfNeeded()
        }
        .sheet(isPresented: $isStepReorderPresented) {
            if store.usesBoundedEditorSteps {
                HostedStepReorderSheet(ownerIdentity: store.stepOwnerIdentity)
                    .ktAdaptiveSheetSizing()
            } else {
                StepReorderSheet(taskId: draft.id, steps: reorderableSteps) { reorderedSteps in
                    steps = reorderedSteps
                }
                .ktAdaptiveSheetSizing()
            }
        }
    }

    private func editorAccessPresentation(scrollProxy: ScrollViewProxy) -> some View {
        editorCatalogPresentations(scrollProxy: scrollProxy)
        .subscriptionPresentationHost(source: .attachments) {
            let workspaceAccess = store.hostedWorkspaceAccessResolution(
                billingIsEnabled: billing.isEnabled,
                billingAccess: billing.workspaceAccess,
                billingIssue: billing.billingAvailabilityIssue,
                accountVerificationErrorMessage: billing.accountVerificationErrorMessage,
                billingRevision: billing.workspaceAccessRefreshRevision
            )
            if SubscriptionParentPresentationPolicy
                .shouldCloseTaskEditorAfterAttachmentsDismissal(
                    workspaceAccess: workspaceAccess
                ) {
                store.closeTaskEditor()
            }
        }
        .onChange(of: accessPolicy, initial: true) { _, policy in
            let access = policy.effectiveAttachmentAccess
            store.reconcileTaskAttachmentAccess(access)
            if access == .allowed {
                if draft.id > 0 {
                    reloadAttachments()
                }
                return
            }
            // Temporary checks retain upload sources; confirmed feature
            // denial clears them in the store. Never cancel failed rows
            // merely because the foreground overview is refreshing.
            isFileImporterPresented = false
            isPhotoPickerPresented = false
            selectedPhotoItems = []
            dismissPreview()
            shareItem = nil
            pendingDeleteAttachment = nil
            if let id = preparingAttachmentActionId { store.attachmentCatalogViewport.pin(id, active: false) }
            preparingAttachmentActionId = nil
            attachmentActionIdentity = UUID()
            if !policy.permitsEditing {
                focusedPrimaryField = nil
                isNewStepComposerFocused = false
                isActivityComposerFocused = false
                isTagManagerPresented = false
                isCreateTagPresented = false
                isTagPickerPresented = false
                isStepReorderPresented = false
                pendingDestructiveAction = nil
                pendingDeleteActivity = nil
            }
        }
    }

    private func editorRemovalConfirmations(scrollProxy: ScrollViewProxy) -> some View {
        return editorAccessPresentation(scrollProxy: scrollProxy)
        .onChange(of: store.attachmentCatalogViewport.window?.restorationGeneration) {
            if let id = store.attachmentCatalogViewport.window?.restorationID {
                scrollProxy.scrollTo(attachmentScrollID(id), anchor: .top)
            }
        }
        .onChange(of: store.stepCatalogViewport.window?.restorationGeneration) {
            if let id = store.stepCatalogViewport.window?.restorationID {
                scrollProxy.scrollTo("checklist-step-\(id)", anchor: .top)
            }
        }
        .onChange(of: store.attachmentCatalogViewport.hasLostAuthority) { _, denied in
            if denied {
                attachmentActionIdentity = UUID(); preparingAttachmentActionId = nil
                pendingDeleteAttachment = nil; dismissPreview(); shareItem = nil
            }
        }
        .alert(
            pendingDestructiveAction?.title ?? "Confirm task action",
            isPresented: Binding(
                get: { pendingDestructiveAction != nil },
                set: { if !$0 { pendingDestructiveAction = nil } }
            ),
            presenting: pendingDestructiveAction
        ) { action in
            Button(action.buttonTitle, role: .destructive) {
                performDestructiveAction(action)
            }
            Button("Cancel", role: .cancel) {
                pendingDestructiveAction = nil
            }
        } message: { action in
            Text(action.message(for: draft))
        }
        .alert("Delete attachment?", isPresented: Binding(
            get: { pendingDeleteAttachment != nil },
            set: { if !$0 { pendingDeleteAttachment = nil } }
        ), presenting: pendingDeleteAttachment) { attachment in
            Button("Delete \(attachment.displayName)", role: .destructive) {
                pendingDeleteAttachment = nil
                let owner = attachmentPresentationIdentity
                Task { guard attachmentPresentationIdentity == owner else { return }; await store.deleteAttachment(attachment) }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteAttachment = nil
            }
        } message: { attachment in
            Text("This permanently removes \(attachment.displayName) from this task.")
        }
        .alert("Delete activity update?", isPresented: Binding(
            get: { pendingDeleteActivity != nil },
            set: { if !$0 { pendingDeleteActivity = nil } }
        ), presenting: pendingDeleteActivity) { entry in
            Button("Delete Update", role: .destructive) {
                pendingDeleteActivity = nil
                Task { await deleteActivity(entry) }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteActivity = nil
            }
        } message: { _ in
            Text("This removes the update from this task's activity.")
        }
    }

    private func editorActionPresentations(scrollProxy: ScrollViewProxy) -> some View {
        let pickerOwner = attachmentPickerOwner
        return editorRemovalConfirmations(scrollProxy: scrollProxy)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true,
            onCompletion: { handleFileImport($0, owner: pickerOwner) }
        )
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $selectedPhotoItems,
            matching: .any(of: [.images, .videos])
        )
        .quickLookPreview(Binding(
            get: { previewFile?.url },
            set: { if $0 == nil { dismissPreview() } }
        ))
        #if os(iOS)
        .sheet(item: $shareItem) { item in
            AttachmentShareSheet(file: item)
        }
        #endif
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            guard let pickerOwner, pickerOwner == attachmentPresentationIdentity else { return }
            let intent = UUID(); attachmentPickerIntent = intent
            Task { await handlePhotoPickerItems(items, owner: pickerOwner, intent: intent) }
        }
        .task(id: store.selectedTask?.id) {
            store.reconcileTaskAttachmentAccess(accessPolicy.effectiveAttachmentAccess)
            loadDraft()
        }
        .onChange(of: store.taskEditorOperationIdentity) { previous, current in
            if TaskEditorOpenIdentityPolicy.retireDestructiveActions(previous: previous, current: current,
                pending: &pendingDestructiveAction, active: &destructiveActionInProgress) {
                attachmentActionIdentity = UUID(); preparingAttachmentActionId = nil
                pendingDeleteAttachment = nil; dismissPreview(); shareItem = nil; selectedPhotoItems = []
                attachmentPickerOwner = nil; attachmentPickerIntent = UUID()
                isFileImporterPresented = false; isPhotoPickerPresented = false
                loadDraft()
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                editorActionPresentations(scrollProxy: scrollProxy)
            }
        }
        // Keep the editor's state identity mounted, but expose neither cached
        // protected content nor actionable controls while access is uncertain.
        .opacity(accessPolicy.permitsEditing ? 1 : 0)
        .disabled(!accessPolicy.permitsEditing)
        .allowsHitTesting(accessPolicy.permitsEditing)
        .accessibilityHidden(!accessPolicy.permitsEditing)
        .overlay {
            if !accessPolicy.permitsEditing {
                VStack(spacing: 20) {
                    if accessPolicy.workspace == .workspaceLimitReached {
                        WorkspaceLimitNotice()
                    } else if accessPolicy.workspace.isChecking {
                        ProgressView("Checking workspace access")
                    } else {
                        Text("Workspace temporarily unavailable")
                            .font(.headline)
                        Text("Your draft and pending uploads are kept here. Retry when your connection returns.")
                            .multilineTextAlignment(.center)
                    }
                    if accessPolicy.workspace != .workspaceLimitReached {
                        Button {
                            retryWorkspaceAccess()
                        } label: {
                            Text("Retry").frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(isRetryingWorkspaceAccess || billing.overviewState == .refreshing)
                    }
                    Button(role: .cancel) { dismiss() } label: {
                        Text("Close editor").frame(minHeight: 44)
                    }
                }
                .frame(maxWidth: 520)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
            }
        }
    }

    @ViewBuilder
    private var editorContent: some View {
        #if os(macOS)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                desktopSection { titleSection }
                if TaskEditorDesktopLayoutPolicy.showsWorkspaceContext(
                    editorUsesSelectedWorkspace: store.editorUsesSelectedWorkspace
                ) {
                    desktopSection { workspaceContextSection }
                }
                desktopSection { locationSection }
                desktopSection { dateSection }
                desktopSection { checklistSection }
                desktopSection { tagSection }
                desktopSection { attachmentsSection }
                if draft.id > 0, !store.editorTaskLists.isEmpty {
                    desktopSection { listInteropSection }
                }
                if draft.id > 0 {
                    desktopSection { destructiveSection }
                }
                desktopSection { activitySection }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color.ktGroupedBackground)
        #else
        Form {
            titleSection
                .simultaneousGesture(activityKeyboardDismissTap)
            workspaceContextSection
                .simultaneousGesture(activityKeyboardDismissTap)
            locationSection
                .simultaneousGesture(activityKeyboardDismissTap)
            dateSection
                .simultaneousGesture(activityKeyboardDismissTap)
            checklistSection
            tagSection
                .simultaneousGesture(activityKeyboardDismissTap)
            attachmentsSection
                .simultaneousGesture(activityKeyboardDismissTap)
            listInteropSection
                .simultaneousGesture(activityKeyboardDismissTap)
            destructiveSection
            activitySection
        }
        #endif
    }

    #if os(macOS)
    private func desktopSection<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        KTDesktopSectionSurface(content: content)
    }
    #endif

    private func performDestructiveAction(_ action: TaskEditorDestructiveAction) {
        dismissActivityKeyboard()
        pendingDestructiveAction = nil
        destructiveActionInProgress = action
        saveErrorMessage = nil
        let account = store.accountSessionGeneration, openID = store.taskEditorOperationIdentity
        let submittedTask = draft
        Task { @MainActor in
            guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) else { return }
            let didComplete: Bool
            switch action {
            case .archive:
                didComplete = await store.archiveTask(submittedTask)
            case .delete:
                didComplete = await store.deleteTask(submittedTask)
            }
            guard store.accountSessionGeneration == account,
                  store.taskEditorOperationIdentity == openID || (didComplete && !store.isTaskEditorPresented && store.taskEditorOperationIdentity == nil) else { return }
            destructiveActionInProgress = nil
            if didComplete || store.selectedTask == nil {
                dismiss()
            } else {
                saveErrorMessage = store.errorMessage ?? action.failureMessage
            }
        }
    }

    @ViewBuilder
    private var titleSection: some View {
        Section {
            if platform.isDesktop {
                TextField(
                    "Task title",
                    text: $draft.title,
                    prompt: Text("Task title"),
                    axis: .vertical
                )
                .font(.title3.weight(.semibold))
                .lineLimit(1...3)
                .focused($focusedPrimaryField, equals: .title)
                .ktDesktopInputSurface(isFocused: focusedPrimaryField == .title)

                TextField(
                    "Description",
                    text: Binding(
                        get: { draft.description ?? "" },
                        set: { draft.description = $0 }
                    ),
                    prompt: Text("Description"),
                    axis: .vertical
                )
                .lineLimit(4...10)
                .focused($focusedPrimaryField, equals: .description)
                .ktDesktopInputSurface(isFocused: focusedPrimaryField == .description)
            } else {
                TextField("Task title", text: $draft.title, axis: .vertical)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1...3)
                TextField(
                    "Description",
                    text: Binding(
                        get: { draft.description ?? "" },
                        set: { draft.description = $0 }
                    ),
                    axis: .vertical
                )
                .lineLimit(4...10)
            }
        } header: {
            Text("Task")
        }
    }

    @ViewBuilder
    private func editorCatalogPicker(_ picker: TaskEditorCatalogPicker) -> some View {
        let options = store.editorCatalogViewport
        let owner = options.selectionOwner
        switch picker {
        case .board:
            EditorCatalogPickerSheet(title: "Boards", choices: options.boards, name: { $0.name },
                selectedID: draft.boardId, reload: { query, force in
                    guard options.ownsSelection(owner) else { return }
                    _ = await options.loadBoards(query: query, selectedID: draft.boardId, force: force)
                }, select: { board in
                    draft.boardId = board.id; draft.boardName = board.name
                    let category = draft.category
                    Task {
                        let loaded = await options.loadColumns(boardID: board.id, name: category, query: "", force: true)
                        guard loaded, options.ownsSelection(owner), draft.boardId == board.id, draft.category == category else { return }
                        draft.category = options.columns.selected?.columnName ?? options.defaultCategory
                        draft.columnName = draft.category
                    }
                }, synchronizeFailures: options.synchronizeFailures, ownsSelection: { options.ownsSelection(owner) })
        case .column:
            EditorCatalogPickerSheet(title: "Columns", choices: options.columns, name: { $0.columnName },
                selectedID: options.columns.selected?.id, reload: { query, force in
                    guard options.ownsSelection(owner) else { return }
                    _ = await options.loadColumns(boardID: draft.boardId, name: draft.category, query: query, force: force)
                }, select: { column in
                    draft.category = column.columnName; draft.columnName = column.columnName
                }, synchronizeFailures: options.synchronizeFailures, ownsSelection: { options.ownsSelection(owner) })
        case .list:
            EditorCatalogPickerSheet(title: "Lists", choices: options.lists, name: { $0.name },
                selectedID: targetListId == 0 ? nil : targetListId, reload: { query, force in
                    guard options.ownsSelection(owner) else { return }
                    _ = await options.loadLists(query: query, selectedID: targetListId == 0 ? nil : targetListId, force: force)
                }, select: { list in targetListId = list.id }, synchronizeFailures: options.synchronizeFailures,
                ownsSelection: { options.ownsSelection(owner) })
        }
    }

    private func retryEditorCatalogs() async {
        let options = store.editorCatalogViewport
        guard let context = options.contextIdentity else { return }
        _ = await store.retryTaskEditorWorkspaceMetadata()
        guard options.contextIdentity == context, !options.hasLostAuthority else { return }
        let owner = options.selectionOwner
        // Reconcile live independent draft values, not the original task snapshot.
        _ = await options.loadBoards(query: options.boards.query, selectedID: draft.boardId, force: true)
        guard options.ownsSelection(owner) else { return }
        _ = await options.loadLists(query: options.lists.query, selectedID: targetListId == 0 ? nil : targetListId, force: true)
        guard options.ownsSelection(owner) else { return }
        _ = await options.loadColumns(boardID: draft.boardId, name: draft.category, query: options.columnQuery, force: true)
    }

    private func selectInitialEditorListIfNeeded() {
        guard store.usesBoundedEditorCatalogs, targetListId == 0,
              store.editorCatalogViewport.lists.query.isEmpty,
              let first = store.editorCatalogViewport.lists.window?.items.first else { return }
        store.editorCatalogViewport.lists.choose(first); targetListId = first.id
    }

    private var locationSection: some View {
        Section {
            if store.usesBoundedEditorCatalogs {
                TaskEditorCatalogSelectionRow(title: "Board",
                    value: store.editorCatalogViewport.boards.selected?.name ?? "Selected board") {
                    catalogPicker = .board
                }
                .disabled(store.isEditorWorkspaceMetadataLoading || store.editorCatalogViewport.hasLostAuthority)
                TaskEditorCatalogSelectionRow(title: "Column",
                    value: store.editorCatalogViewport.columns.selected?.columnName ?? draft.category) {
                    catalogPicker = .column
                }
                .disabled(store.isEditorWorkspaceMetadataLoading || store.editorCatalogViewport.hasLostAuthority)
            } else {
            Picker("Board", selection: $draft.boardId) {
                // The retained editor is constructed before its draft-loading
                // task runs. Keep that initial selection valid on macOS too.
                if draft.boardId == 0, !editorBoards.contains(where: { $0.id == 0 }) {
                    Text("Choose a board").tag(0)
                }
                ForEach(editorBoards) { board in
                    Text(board.name).tag(board.id)
                }
            }
            .onChange(of: draft.boardId) { _, boardId in
                let nextColumns = store.editorColumnsByBoard[boardId] ?? []
                if !nextColumns.contains(where: { $0.columnName == draft.category }) {
                    draft.category = nextColumns.first?.columnName ?? draft.category
                }
            }
            .disabled(store.isEditorWorkspaceMetadataLoading)

            Picker("Column", selection: $draft.category) {
                ForEach(columns) { column in
                    Text(column.columnName).tag(column.columnName)
                }
            }
            .disabled(columns.isEmpty || store.isEditorWorkspaceMetadataLoading)
            }

            Picker("Priority", selection: Binding(get: { draft.effectivePriority }, set: { priority in
                draft.priority = priority.rawValue
                draft.colorKey = priority.rawValue
            })) {
                ForEach(Priority.allCases) { priority in
                    Label(priority.rawValue, systemImage: priority == .none ? "minus.circle" : "flag.fill")
                        .tag(priority)
                }
            }
        } header: {
            TaskEditorCatalogSectionHeader(isLoading: store.isEditorWorkspaceMetadataLoading)
        } footer: {
            if !store.isEditorWorkspaceMetadataLoading, let error = store.editorWorkspaceMetadataError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                    if store.usesBoundedEditorCatalogs {
                        Button { Task { await retryEditorCatalogs() } } label: {
                            Text("Retry workspace options").frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var workspaceContextSection: some View {
        if !store.editorUsesSelectedWorkspace {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "building.2")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Workspace")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(store.editorWorkspaceName)
                            .font(.body.weight(.medium))
                    }
                    Spacer()
                    Button("Open Workspace") {
                        Task { await store.openSelectedTaskWorkspace() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } footer: {
                Text("This task belongs to another workspace. You can edit it here without changing your current workspace.")
            }
        }
    }

    private var dateSection: some View {
        Section {
            OptionalDateRow(title: "Start", date: $draft.startAt)
                .disabled(draft.hasDateOnlyDue)
            OptionalDateRow(title: "Due", date: $draft.dueAt, dateOnly: draft.hasDateOnlyDue,
                            suggestedDate: { TaskDateDefaults.suggestedDueDate() })
            if draft.hasDateOnlyDue {
                Button("Add due time") { draft.addDueTime() }
                Text("Add a due time or clear the all-day date to set a start or end time.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let overdueText = TaskDateGrouping.overdueDetailText(draft) {
                Label(overdueText, systemImage: "exclamationmark.circle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("EditorDueOverdue")
            }
            if draft.dueAt != nil {
                Picker("Due reminder", selection: Binding(
                    get: { TaskReminderOption.option(for: draft.reminderOffsetMinutes) },
                    set: { option in
                        guard option != .custom else { return }
                        draft.reminderOffsetMinutes = option.minutes
                    }
                )) {
                    ForEach(TaskReminderOption.options(for: draft.reminderOffsetMinutes)) { option in
                        Text(option.title).tag(option)
                    }
                }
            } else {
                LabeledContent("Due reminder", value: "Add a due date first")
                    .foregroundStyle(.secondary)
            }
            OptionalDateRow(title: "End", date: $draft.endAt)
                .disabled(draft.hasDateOnlyDue)
            Picker("Recurrence", selection: Binding(get: { draft.recurrenceKind ?? "None" }, set: { value in
                draft.recurrenceKind = value == "None" ? nil : value
            })) {
                ForEach(["None", "Daily", "Weekly", "Monthly"], id: \.self) { value in
                    Text(value).tag(value)
                }
            }
            if let label = RecurrenceIntervalPresentation.intervalLabel(kind: draft.recurrenceKind, interval: draft.recurrenceInterval ?? 1) {
                Stepper(label, value: Binding(get: { draft.recurrenceInterval ?? 1 }, set: { draft.recurrenceInterval = $0 }), in: 1...30)
            }
        } header: {
            Text("Dates")
        }
        .onChange(of: draft.dueAt) { _, dueAt in
            if dueAt == nil {
                draft.reminderOffsetMinutes = nil
            }
        }
    }

    private var tagSection: some View {
        Section {
            if store.usesBoundedEditorCatalogs, let selectedTagLimitMessage {
                Text(selectedTagLimitMessage).foregroundStyle(.orange)
                    .accessibilityIdentifier("editor-tag-field-limit")
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Selected tags")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if selectedTags.isEmpty {
                    Text("No tags selected")
                        .foregroundStyle(.secondary)
                } else {
                    FlowLayout(spacing: 8, rowSpacing: 0, constrainToWidth: true) {
                        if !store.usesBoundedEditorCatalogs {
                            ForEach(selectedTags, id: \.self) { tag in
                                SelectedTagChip(name: tag, color: tagColor(tag)) { removeTag(tag) }
                            }
                        } else {
                            ForEach(selectedTags.map { EditorRawTagName(value: $0) }) { tag in
                                SelectedTagChip(name: tag.value, color: tagColor(tag.value)) {
                                    removeTag(tag.value)
                                }
                            }
                        }
                    }
                }
            }
            Button {
                isCreateTagPresented = true
            } label: {
                HStack {
                    Label("Create tag", systemImage: "plus.circle")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                isTagPickerPresented = true
            } label: {
                HStack {
                    Label("Add from catalog", systemImage: "tag.fill")
                    Spacer()
                    if let count = editorTagDiscoveryCount {
                        Text("\(count)")
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                isTagManagerPresented = true
            } label: {
                HStack {
                    Label("Manage tag catalog", systemImage: "tag")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } header: {
            Text("Tags")
        }
    }

    @ViewBuilder private var checklistSection: some View {
        if store.usesBoundedEditorSteps { hostedChecklistSection }
        else { legacyChecklistSection }
    }

    private var legacyChecklistSection: some View {
        Section {
            if steps.isEmpty {
                Text("No checklist items yet")
                    .foregroundStyle(.secondary)
            }
            ForEach(steps.indices, id: \.self) { index in
                HStack(spacing: 10) {
                    Button {
                        steps[index].isComplete.toggle()
                        steps[index].completedAt = steps[index].isComplete ? Date() : nil
                        let item = steps[index]
                        if item.id > 0 {
                            if let task = store.selectedTask {
                                var original = item
                                original.isComplete.toggle()
                                Task { await store.toggleChecklistStep(original, for: task) }
                            }
                        }
                    } label: {
                        Image(systemName: steps[index].isComplete ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(steps[index].isComplete ? .green : .secondary)
                    }
                    .buttonStyle(.plain)
                    TextField("Checklist item", text: $steps[index].title)
                        .strikethrough(steps[index].isComplete)
                        .foregroundStyle(steps[index].isComplete ? .secondary : .primary)
                        .onSubmit {
                            let item = steps[index]
                            if item.id > 0 {
                                Task { await store.saveStep(item) }
                            }
                        }
                    Button(role: .destructive) {
                        let item = steps[index]
                        steps.removeAll { $0.id == item.id && $0.position == item.position }
                        Task { await store.deleteStep(item) }
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
            HStack {
                newChecklistItemField
                Button(action: addStep) {
                    Text("Add")
                        .fontWeight(.semibold)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityIdentifier("task-checklist-add")
                    .disabled(newStepTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            HStack {
                Text("Checklist")
                Spacer()
                if canReorderSteps {
                    Button {
                        isStepReorderPresented = true
                    } label: {
                        Label("Reorder", systemImage: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                Text("\(completedSteps)/\(steps.count)")
            }
        }
    }

    private var hostedChecklistSection: some View {
        let viewport = store.stepCatalogViewport
        let context = store.stepOwnerIdentity
        let window = viewport.window
        return Section {
            if viewport.isAwaitingInitialPage {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Loading checklist…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("task-checklist-loading")
            }
            else if viewport.totalCount == 0 { Text("No checklist items yet").foregroundStyle(.secondary) }
            if window?.hasEarlier == true {
                Button("Earlier checklist items") { pageHostedSteps(forward: false, context: context, window: window) }
                    .disabled(viewport.isLoading || viewport.isWriting)
                    .frame(minHeight: 44)
            }
            ForEach(viewport.items) { step in
                VStack(alignment: .leading, spacing: 4) {
                    hostedStepRow(step, context: context)
                    if let currentTitle = viewport.conflictingTitles[step.id] {
                        Text("Current title: \(currentTitle)").font(.callout).foregroundStyle(.secondary)
                        ViewThatFits(in: .horizontal) {
                            HStack { stepConflictActions(step.id, context: context) }
                            VStack(alignment: .leading) { stepConflictActions(step.id, context: context) }
                        }
                    }
                }
            }
            if let message = viewport.errorMessage {
                Text(message).foregroundStyle(.secondary).accessibilityIdentifier("task-checklist-error")
            }
            if let message = viewport.appendUncertaintyMessage { Text(message).foregroundStyle(.secondary) }
            if viewport.errorMessage != nil || viewport.appendUncertaintyMessage != nil {
                Button("Retry checklist") {
                    Task { @MainActor in
                        guard store.stepOwnerIdentity == context else { return }
                        await store.loadEditorSteps()
                    }
                }
                .disabled(viewport.isLoading || viewport.isWriting)
                .frame(minHeight: 44)
            } else if window?.hasMore == true {
                // Rows prefetch as they approach the viewport edge. Keep an
                // explicit continuation for keyboard and accessibility users.
                Button("More checklist items") { pageHostedSteps(forward: true, context: context, window: window) }
                    .disabled(viewport.isLoading || viewport.isWriting)
                    .frame(minHeight: 44)
            }
            HStack {
                newChecklistItemField
                Button(action: addStep) {
                    Text("Add").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("task-checklist-add")
                .disabled(!viewport.canAppend || newStepTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            HStack {
                Text("Checklist")
                Spacer()
                if canReorderSteps {
                    Button { isStepReorderPresented = true } label: { Label("Reorder", systemImage: "arrow.up.arrow.down") }
                        .buttonStyle(.bordered).frame(minHeight: 44)
                }
                Text(checklistSummary)
            }
        }
    }

    private func hostedStepRow(_ step: TaskStep, context: String) -> some View {
        let window = store.stepCatalogViewport.window
        return HStack(spacing: 10) {
            Button {
                guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
                var updated = store.stepCatalogViewport.items.first { $0.id == step.id } ?? step
                updated.isComplete.toggle(); updated.completedAt = updated.isComplete ? Date() : nil
                saveHostedStep(updated, context: context, window: window, completionOnly: true)
            } label: {
                Image(systemName: step.isComplete ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(step.isComplete ? .green : .secondary).frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain).accessibilityLabel(step.isComplete ? "Mark checklist item open" : "Complete checklist item")
            TextField("Checklist item", text: Binding(get: {
                store.stepCatalogViewport.items.first { $0.id == step.id }?.title ?? step.title
            }, set: { title in
                guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
                var updated = store.stepCatalogViewport.items.first { $0.id == step.id } ?? step
                updated.title = title; store.stepCatalogViewport.edit(updated)
            }))
            .strikethrough(step.isComplete).foregroundStyle(step.isComplete ? .secondary : .primary)
            .onSubmit {
                guard let updated = store.stepCatalogViewport.items.first(where: { $0.id == step.id }) else { return }
                saveHostedStep(updated, context: context, window: window)
            }
            Button(role: .destructive) {
                Task { @MainActor in
                    guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
                    _ = await store.deleteEditorStep(step)
                }
            } label: { Image(systemName: "trash").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Delete checklist item")
        }
        .disabled(store.isEditorStepMutationBusy || isSavingTask)
        .id("checklist-step-\(step.id)")
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
            store.stepCatalogViewport.setVisible(step.id, visible: visible)
            if visible {
                Task { @MainActor in
                    guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
                    await store.stepCatalogViewport.continueVisible()
                }
            }
        }
        .onDisappear {
            guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
            store.stepCatalogViewport.setVisible(step.id, visible: false)
        }
    }

    @ViewBuilder
    private func stepConflictActions(_ id: Int, context: String) -> some View {
        Button("Keep my title") {
            Task { await store.resolveEditorStepTitleConflict(id, keepDraft: true, context: context) }
        }
        .frame(minHeight: 44)
        Button("Use current title") {
            Task { await store.resolveEditorStepTitleConflict(id, keepDraft: false, context: context) }
        }
        .frame(minHeight: 44)
    }

    private func saveHostedStep(_ step: TaskStep, context: String, window: AgendaItemWindow<TaskStep>?, completionOnly: Bool = false) {
        Task { @MainActor in
            guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window,
                  completionOnly || store.stepCatalogViewport.drafts[step.id] == step else { return }
            _ = await store.saveEditorStep(step, completionOnly: completionOnly)
        }
    }

    private func pageHostedSteps(forward: Bool, context: String, window: AgendaItemWindow<TaskStep>?) {
        Task { @MainActor in
            guard store.stepOwnerIdentity == context, store.stepCatalogViewport.window === window else { return }
            if forward { await store.stepCatalogViewport.next() } else { await store.stepCatalogViewport.previous() }
        }
    }

    @ViewBuilder
    private var newChecklistItemField: some View {
        if platform.isDesktop {
            TextField("New checklist item", text: $newStepTitle)
                .focused($isNewStepComposerFocused)
                .ktDesktopInputSurface(isFocused: isNewStepComposerFocused)
                .onSubmit(addStep)
                .accessibilityIdentifier("task-checklist-new-item")
        } else {
            TextField("New checklist item", text: $newStepTitle)
                .submitLabel(.done)
                .onSubmit(addStep)
                .accessibilityIdentifier("task-checklist-new-item")
        }
    }

    private var attachmentsSection: some View {
        Section {
            if draft.id == 0 {
                Label("Save the task before adding attachments.", systemImage: "paperclip")
                    .foregroundStyle(.secondary)
            } else {
                switch accessPolicy.effectiveAttachmentAccess {
                case .allowed:
                    availableAttachmentsContent
                case .requiresPersonal:
                    PersonalRequiredView(featureKey: "attachments.enabled") {
                        subscriptionPresentation.present(.attachments, commerceVisible: billing.commerceVisible)
                    }
                case .checking:
                    BillingAccessCheckingView(message: "Checking attachment access with Kanban.")
                case .unavailable:
                    BillingUnavailableNotice(
                        message: billing.billingAvailabilityIssue?.message
                            ?? "Kanban could not verify attachment access right now. Your account has not been changed."
                    ) {
                        await billing.refreshAccountBilling(forceRefresh: true)
                    }
                }
            }
        } header: {
            HStack {
                Text("Attachments")
                Spacer()
                if draft.id > 0, accessPolicy.effectiveAttachmentAccess == .allowed {
                    if let count = store.editorAttachmentCount { Text("\(count)") }
                }
            }
        }
    }

    @ViewBuilder
    private var availableAttachmentsContent: some View {
        if shouldShowAttachmentLoadingRow {
            HStack {
                ProgressView()
                Text("Loading attachments...")
                    .foregroundStyle(.secondary)
            }
        }

        if let message = store.editorAttachmentError {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.orange)
            Button("Refresh attachments") { reloadAttachments() }
                .frame(minHeight: 44)
        }

        ForEach(store.attachmentUploadRows) { row in
            if let receipt = store.completedAttachmentReceipts[row.id], store.isAttachmentCatalogCurrent, !store.attachmentCatalogViewport.hasLostAuthority {
                attachmentRow(receipt, catalogRow: false)
            } else {
                AttachmentUploadRowView(
                    row: row,
                    canRetry: store.canRetryAttachmentUpload(row),
                    cancel: { store.cancelAttachmentUpload(row) },
                    retry: { store.retryAttachmentUpload(row) }
                )
            }
        }

        if store.editorAttachments.isEmpty
            && store.attachmentUploadRows.isEmpty
            && !store.isLoadingEditorAttachments
            && store.editorAttachmentError == nil {
            Text("No attachments yet.")
                .foregroundStyle(.secondary)
        }

        if store.usesBoundedDiscoveryCatalogs, store.attachmentCatalogViewport.window?.hasEarlier == true {
            Button("Previous attachments") { continueAttachments(forward: false) }.frame(minHeight: 44)
                .disabled(store.isLoadingEditorAttachments)
        }
        ForEach(store.editorAttachments) { attachment in
            attachmentRow(attachment)
        }
        if store.usesBoundedDiscoveryCatalogs, store.attachmentCatalogViewport.window?.hasMore == true {
            Button("More attachments") { continueAttachments(forward: true) }.frame(minHeight: 44)
                .disabled(store.isLoadingEditorAttachments)
        }

        Menu {
            Button {
                attachmentPickerOwner = attachmentPresentationIdentity
                isFileImporterPresented = true
            } label: {
                Label("Choose Files", systemImage: "folder")
            }
            Button {
                attachmentPickerOwner = attachmentPresentationIdentity
                isPhotoPickerPresented = true
            } label: {
                Label("Choose Photos or Videos", systemImage: "photo.on.rectangle")
            }
        } label: {
            Label("Add attachment", systemImage: "paperclip")
        }
        .disabled(store.usesBoundedDiscoveryCatalogs && store.attachmentCatalogViewport.hasLostAuthority)
    }

    @ViewBuilder
    private var listInteropSection: some View {
        if draft.id > 0, !store.editorTaskLists.isEmpty {
            Section {
                if store.usesBoundedEditorCatalogs {
                    TaskEditorCatalogSelectionRow(title: "List",
                        value: store.editorCatalogViewport.lists.selected?.name
                            ?? store.editorTaskLists.first(where: { $0.id == targetListId })?.name ?? "Choose a list") {
                        catalogPicker = .list
                    }
                    .disabled(store.isEditorWorkspaceMetadataLoading || store.editorCatalogViewport.hasLostAuthority)
                } else {
                    Picker("List", selection: $targetListId) {
                        ForEach(store.editorTaskLists) { list in Text(list.name).tag(list.id) }
                    }.disabled(store.isEditorWorkspaceMetadataLoading)
                }
                Button {
                    Task {
                        let listId = targetListId == 0 ? store.editorTaskLists.first?.id ?? 0 : targetListId
                        guard listId != 0 else { return }
                        await store.convertTaskToListItem(taskId: draft.id, listId: listId)
                        listCopyMessage = "Copied to \(store.editorTaskLists.first { $0.id == listId }?.name ?? "list")."
                    }
                } label: {
                    Label("Copy task to list", systemImage: "list.bullet.rectangle")
                }
                if let listCopyMessage {
                    Text(listCopyMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Lists")
            } footer: {
                Text("Creates a list item from this task without changing the board task.")
            }
        }
    }

    @ViewBuilder
    private var destructiveSection: some View {
        if draft.id > 0 {
            Section {
                Button("Archive task", role: .destructive) {
                    dismissActivityKeyboard()
                    pendingDestructiveAction = .archive
                }

                Button("Delete task", role: .destructive) {
                    dismissActivityKeyboard()
                    pendingDestructiveAction = .delete
                }
            }
        }
    }

    private var activitySection: some View {
        Section {
            if draft.id == 0 {
                Label("Save the task before posting activity.", systemImage: "text.bubble")
                    .foregroundStyle(.secondary)
            } else {
                activityComposer
                    .id(Self.activityComposerScrollID)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                activityFeedCard
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        } header: {
            HStack {
                Text("Activity")
                Spacer()
                if store.isLoadingSelectedTaskActivity && !store.selectedTaskActivityEntries.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }

    private var activityFeedCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = activityLocalErrorMessage ?? store.selectedTaskActivityErrorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)

                if store.isLoadingSelectedTaskActivity || !store.selectedTaskActivityEntries.isEmpty {
                    Divider()
                        .padding(.leading, 12)
                }
            }

            if store.isLoadingSelectedTaskActivity && store.selectedTaskActivityEntries.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading activity...")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            } else if store.selectedTaskActivityEntries.isEmpty && store.selectedTaskActivityErrorMessage == nil {
                Text("No activity yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ForEach(Array(store.selectedTaskActivityEntries.enumerated()), id: \.element.id) { index, entry in
                    TaskActivityEntryRow(
                        entry: entry,
                        isBusy: isActivityBusy,
                        edit: { beginEditingActivity(entry) },
                        delete: { pendingDeleteActivity = entry }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    if index < store.selectedTaskActivityEntries.count - 1 {
                        Divider()
                            .padding(.leading, 12)
                    }
                }
            }
            if store.selectedTaskActivityWindow?.hasNewer == true || store.selectedTaskActivityWindow?.hasOlder == true
                || store.selectedTaskActivityErrorMessage != nil {
                HStack {
                    if store.selectedTaskActivityWindow?.hasNewer == true {
                        Button { Task { await store.loadNewerTaskActivity() } } label: {
                            Text("Newer updates").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Newer updates")
                    }
                    Spacer()
                    if store.selectedTaskActivityWindow?.hasOlder == true {
                        Button { Task { await store.loadOlderTaskActivity() } } label: {
                            Text("Older updates").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Older updates")
                    }
                    if store.selectedTaskActivityErrorMessage != nil {
                        Button { Task { await store.loadSelectedTaskActivity() } } label: {
                            Text("Refresh").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Refresh activity")
                    }
                }
                .font(.footnote)
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .padding(.horizontal, 12)
                .disabled(store.isLoadingSelectedTaskActivity)
            }
        }
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.separator.opacity(0.16), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .simultaneousGesture(activityKeyboardDismissTap)
    }

    private var activityComposer: some View {
        VStack(alignment: .leading, spacing: 12) {
            activityComposerField

            HStack {
                if editingActivityId != nil {
                    Button("Cancel edit") {
                        cancelEditingActivity()
                    }
                    .disabled(isActivityBusy)
                }

                Spacer()

                Button {
                    submitActivity()
                } label: {
                    HStack(spacing: 6) {
                        if isActivityBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(editingActivityId == nil ? "Post update" : "Save update")
                    }
                    .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isActivityBusy || store.isLoadingSelectedTaskActivity || activityDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(activityComposerFrameReporter)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.separator.opacity(0.18), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var activityComposerField: some View {
        if platform.isDesktop {
            TextField("Post a status update or comment", text: $activityDraft, axis: .vertical)
                .font(.body)
                .lineLimit(2...6)
                .frame(minHeight: 42, alignment: .topLeading)
                .focused($isActivityComposerFocused)
                .ktDesktopInputSurface(isFocused: isActivityComposerFocused)
                .disabled(isActivityBusy || store.isLoadingSelectedTaskActivity)
        } else {
            TextField("Post a status update or comment", text: $activityDraft, axis: .vertical)
                .font(.body)
                .lineLimit(2...6)
                .frame(minHeight: 42, alignment: .topLeading)
                .focused($isActivityComposerFocused)
                .disabled(isActivityBusy || store.isLoadingSelectedTaskActivity)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if let saveErrorMessage {
                Text(saveErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
            }
            if store.taskEditorSaveReceipt != nil {
                Button("Check saved changes", action: reconcileSavedChanges)
                    .frame(minHeight: 44)
                    .disabled(isEditorBusy)
            }

            HStack(spacing: 10) {
                Button {
                    dismissActivityKeyboard()
                    dismiss()
                } label: {
                    Text("Cancel")
                        .font(.headline)
                        .frame(minWidth: 92)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isEditorBusy ? .secondary : .primary)
                .background(Color.ktSecondaryGroupedBackground.opacity(0.82), in: Capsule())
                .disabled(isEditorBusy)

                Button {
                    dismissActivityKeyboard()
                    save()
                } label: {
                    HStack(spacing: 8) {
                        if isEditorBusy {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text(primaryBusyTitle)
                        } else {
                            Image(systemName: "checkmark")
                            Text("Save")
                        }
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                .foregroundStyle(saveButtonIsActive ? .white : .secondary)
                .background(primaryButtonBackground, in: Capsule())
                .disabled(!canSave)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: saveErrorMessage == nil ? 28 : 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: saveErrorMessage == nil ? 28 : 22, style: .continuous)
                .stroke(.separator.opacity(0.24), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        .padding(.horizontal, KTDesign.screenPadding)
        .padding(.bottom, platform.deviceClass == .tablet ? 10 : 2)
    }

    private var canSave: Bool {
        accessPolicy.permitsEditing && !isEditorBusy && store.taskEditorSaveReceipt == nil &&
        (!store.usesBoundedEditorSteps || !store.stepCatalogViewport.hasLostAuthority) &&
        (!store.usesBoundedEditorSteps || store.stepCatalogViewport.dirtySteps.isEmpty || store.hasCoherentEditorSteps) &&
        !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        draft.boardId != 0 &&
        !draft.category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var saveButtonIsActive: Bool {
        isEditorBusy || canSave
    }

    private var isEditorBusy: Bool {
        isSavingTask || isReconcilingTaskSave || destructiveActionInProgress != nil || store.isEditorStepMutationBusy
    }

    private var primaryBusyTitle: String {
        destructiveActionInProgress?.progressTitle ?? "Saving..."
    }

    private var primaryButtonBackground: Color {
        if destructiveActionInProgress == .delete {
            return .red
        }
        return saveButtonIsActive ? Color.accentColor : Color.secondary.opacity(0.16)
    }

    private var activityKeyboardDismissTap: some Gesture {
        TapGesture().onEnded {
            guard isActivityComposerFocused else { return }
            dismissActivityKeyboard()
        }
    }

    @ViewBuilder
    private var activityKeyboardDismissInstaller: some View {
        #if os(iOS)
        ActivityKeyboardDismissInstaller(
            isEnabled: isActivityComposerFocused,
            protectedFrame: activityComposerWindowFrame
        ) {
            dismissActivityKeyboard()
        }
        #else
        EmptyView()
        #endif
    }

    @ViewBuilder
    private var activityComposerFrameReporter: some View {
        #if os(iOS)
        ActivityComposerFrameReporter { frame in
            activityComposerWindowFrame = frame
        }
        #else
        EmptyView()
        #endif
    }

    private var shouldShowAttachmentLoadingRow: Bool {
        store.isLoadingEditorAttachments &&
        store.editorAttachments.isEmpty &&
        store.attachmentUploadRows.isEmpty
    }

    private func loadDraft() {
        guard let task = store.selectedTask else { return }
        isSavingTask = false
        isReconcilingTaskSave = false
        saveErrorMessage = nil
        draft = task
        if store.usesBoundedEditorSteps { draft.steps = nil }
        steps = store.usesBoundedEditorSteps ? [] : store.selectedTaskSteps.isEmpty ? task.steps ?? [] : store.selectedTaskSteps
        selectedTags = !store.usesBoundedEditorCatalogs ? TagFormatting.split(task.tags) : EditorTagDraftNames.distinctInput(task.tags ?? "")
        targetListId = store.editorTaskLists.first?.id ?? 0
        if store.usesBoundedEditorCatalogs,
           let first = store.editorCatalogViewport.lists.window?.items.first {
            store.editorCatalogViewport.lists.choose(first); targetListId = first.id
        }
        activityDraft = ""
        editingActivityId = nil
        activityLocalErrorMessage = nil
        if task.id > 0, accessPolicy.effectiveAttachmentAccess == .allowed {
            reloadAttachments()
        }
        if task.id > 0 {
            if !store.isLoadingSelectedTaskActivity && store.selectedTaskActivityEntries.isEmpty {
                Task { await store.loadSelectedTaskActivity() }
            }
        }
    }

    private func retryWorkspaceAccess() {
        guard !isRetryingWorkspaceAccess else { return }
        isRetryingWorkspaceAccess = true
        let accountGeneration = store.accountSessionGeneration
        Task {
            defer { isRetryingWorkspaceAccess = false }
            // An unchanged entitlement revision still needs an explicit workspace
            // retry after a workspace-only outage; a Billing refresh alone is not enough.
            await store.retryHostedWorkspaceAccess(billingIsEnabled: billing.isEnabled, force: true) {
                await billing.refreshAccountBilling(forceRefresh: true)
                guard store.accountSessionGeneration == accountGeneration,
                      billing.overviewState == .current,
                      billing.workspaceAccess == .allowed else { return .notAllowed }
                return .allowed(revision: billing.workspaceAccessRefreshRevision)
            }
        }
    }

    private func save() {
        guard canSave else { return }
        dismissActivityKeyboard()
        draft.tags = !store.usesBoundedEditorCatalogs ? TagFormatting.join(selectedTags) : EditorTagDraftNames.serialize(selectedTags)
        isSavingTask = true
        saveErrorMessage = nil
        let account = store.accountSessionGeneration, openID = store.taskEditorOperationIdentity
        let submittedTask = draft, localSteps = steps
        Task { @MainActor in
            guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) else { return }
            // Sample hosted drafts alongside the store's field baselines, not
            // before scheduling this task while a checkbox receipt can arrive.
            let submittedSteps = store.usesBoundedEditorSteps ? store.stepCatalogViewport.dirtySteps : localSteps
            let didSave = await store.saveTask(submittedTask, steps: submittedSteps)
            guard store.accountSessionGeneration == account, store.taskEditorOperationIdentity == openID else { return }
            if didSave {
                dismiss()
                return
            }
            isSavingTask = false
            saveErrorMessage = store.errorMessage ?? "Task could not be saved. Try again."
        }
    }

    private func reconcileSavedChanges() {
        guard !isEditorBusy else { return }
        let account = store.accountSessionGeneration, openID = store.taskEditorOperationIdentity
        isReconcilingTaskSave = true
        Task { @MainActor in
            guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) else { return }
            let reconciled = await store.reconcileTaskEditorSaveReceipt()
            guard store.accountSessionGeneration == account, store.taskEditorOperationIdentity == openID else { return }
            isReconcilingTaskSave = false
            let currentSteps = store.usesBoundedEditorSteps ? store.stepCatalogViewport.dirtySteps : steps
            guard reconciled, let merged = store.applyTaskEditorSaveReceipt(to: draft, steps: currentSteps) else {
                saveErrorMessage = store.errorMessage ?? "Checklist changes cannot be matched safely to this draft. Your draft is retained and Save remains paused."
                return
            }
            draft = merged.0
            if store.usesBoundedEditorSteps {
                await store.loadEditorSteps()
                guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID) else { return }
            } else { steps = merged.1 }
            saveErrorMessage = nil
        }
    }

    private func submitActivity() {
        let trimmed = activityDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            activityLocalErrorMessage = "Write an update before posting."
            return
        }
        guard trimmed.count <= 4_000 else {
            activityLocalErrorMessage = "Activity updates must be 4000 characters or fewer."
            return
        }
        isActivityBusy = true
        dismissActivityKeyboard()
        activityLocalErrorMessage = nil
        let activityId = editingActivityId
        Task { @MainActor in
            let didSave = await store.saveTaskActivity(body: trimmed, activityId: activityId)
            isActivityBusy = false
            if didSave {
                activityDraft = ""
                editingActivityId = nil
            }
        }
    }

    private func beginEditingActivity(_ entry: TaskActivityEntry) {
        activityDraft = entry.body
        editingActivityId = entry.id
        activityLocalErrorMessage = nil
        isActivityComposerFocused = true
    }

    private func cancelEditingActivity() {
        dismissActivityKeyboard()
        activityDraft = ""
        editingActivityId = nil
        activityLocalErrorMessage = nil
    }

    private func deleteActivity(_ entry: TaskActivityEntry) async {
        dismissActivityKeyboard()
        isActivityBusy = true
        activityLocalErrorMessage = nil
        let didDelete = await store.deleteTaskActivity(entry)
        isActivityBusy = false
        if didDelete, editingActivityId == entry.id {
            cancelEditingActivity()
        }
    }

    private func dismissActivityKeyboard() {
        isActivityComposerFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    #if os(iOS)
    private func alignActivityComposer(
        with proxy: ScrollViewProxy,
        notification: Notification,
        animated: Bool
    ) {
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25

        Task { @MainActor in
            await Task.yield()
            guard isActivityComposerFocused else { return }
            if animated {
                withAnimation(.easeOut(duration: duration)) {
                    proxy.scrollTo(Self.activityComposerScrollID, anchor: .bottom)
                }
            } else {
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    proxy.scrollTo(Self.activityComposerScrollID, anchor: .bottom)
                }
            }
        }
    }
    #endif

    private func addTag(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.usesBoundedEditorCatalogs {
            if selectedTags.contains(where: { EditorTagDraftNames.same($0, trimmed) }) {
                selectedTagLimitMessage = nil
                return
            }
            guard let appended = EditorTagDraftNames.appending(trimmed, to: selectedTags) else {
                selectedTagLimitMessage = EditorTagDraftNames.fieldLimitMessage
                return
            }
            selectedTags = appended
            selectedTagLimitMessage = nil
        } else if !selectedTags.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            selectedTags.append(trimmed)
        }
    }

    private func removeTag(_ value: String) {
        selectedTagLimitMessage = nil
        selectedTags.removeAll { !store.usesBoundedEditorCatalogs
            ? $0.caseInsensitiveCompare(value) == .orderedSame : EditorTagDraftNames.same($0, value) }
    }

    private var editorTagDiscoveryCount: Int? {
        if !store.usesBoundedEditorCatalogs { return store.editorTagCatalog.isEmpty ? nil : store.editorTagCatalog.count }
        let choices = store.editorTagCatalogViewport.picker
        return choices.query.isEmpty ? choices.window?.totalCount : nil
    }

    private func refreshSelectedTagNames() {
        guard store.usesBoundedEditorCatalogs else { return }
        let account = store.accountSessionGeneration, openID = store.taskEditorOperationIdentity
        let owner = store.editorTagCatalogViewport.ownerIdentity, names = selectedTags
        Task {
            guard store.ownsTaskEditorOperation(accountGeneration: account, openID: openID),
                  store.editorTagCatalogViewport.owns(owner),
                  selectedTags.map({ Data($0.utf8) }) == names.map({ Data($0.utf8) }) else { return }
            await store.editorTagCatalogViewport.synchronizeDraftNames(names)
        }
    }

    private func addStep() {
        let trimmed = newStepTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if store.usesBoundedEditorSteps {
            let context = store.stepOwnerIdentity, submitted = newStepTitle
            Task { @MainActor in
                guard store.stepOwnerIdentity == context, newStepTitle == submitted else { return }
                let saved = await store.appendEditorStep(title: submitted)
                guard store.stepOwnerIdentity == context, newStepTitle == submitted else { return }
                if saved != nil { newStepTitle = "" }
            }
            return
        }
        steps.append(TaskStep(id: 0, taskId: draft.id, title: trimmed, isComplete: false, position: steps.count, completedAt: nil))
        newStepTitle = ""
    }

    private func tagColor(_ name: String) -> Color? {
        if store.usesBoundedEditorCatalogs {
            return ColorParser.resolvedColor(hex: store.editorTagCatalogViewport.metadata(forRawName: name)?.colorHex)
        }
        let tag = store.editorTagCatalog.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return ColorParser.resolvedColor(hex: tag?.colorHex)
    }

    private var attachmentPresentationIdentity: String {
        store.attachmentOwnerIdentity
    }

    private func attachmentScrollID(_ id: Int) -> String { "attachment:\(attachmentPresentationIdentity):\(id)" }

    private func attachmentRow(_ attachment: TaskAttachment, catalogRow: Bool = true) -> some View {
        let owner = attachmentPresentationIdentity
        return TaskAttachmentRowView(attachment: attachment,
            isPreparingDownload: preparingAttachmentActionId == attachment.id,
            preview: { previewAttachment(attachment) }, share: { shareAttachment(attachment) },
            delete: { pendingDeleteAttachment = attachment })
            .id(attachmentScrollID(attachment.id))
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                guard catalogRow, store.usesBoundedDiscoveryCatalogs, attachmentPresentationIdentity == owner else { return }
                store.attachmentCatalogViewport.setVisible(attachment.id, visible: visible)
                if visible {
                    Task { guard attachmentPresentationIdentity == owner else { return }; await store.attachmentCatalogViewport.continueVisible() }
                }
            }
            .onDisappear {
                if catalogRow, attachmentPresentationIdentity == owner { store.attachmentCatalogViewport.setVisible(attachment.id, visible: false) }
            }
    }

    private func reloadAttachments() {
        let owner = attachmentPresentationIdentity
        Task { guard attachmentPresentationIdentity == owner else { return }; await store.loadSelectedTaskAttachments() }
    }

    private func continueAttachments(forward: Bool) {
        let owner = attachmentPresentationIdentity
        Task { guard attachmentPresentationIdentity == owner else { return }; await store.continueAttachments(forward: forward) }
    }

    private func handleFileImport(_ result: Result<[URL], Error>, owner: String?) {
        guard let owner, owner == attachmentPresentationIdentity, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
        Task {
            guard attachmentPresentationIdentity == owner else { return }
            do {
                let urls = try result.get()
                let sources = try urls.map(stageFileAttachment)
                await MainActor.run {
                    guard attachmentPresentationIdentity == owner, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
                    store.startStagedAttachmentUploads(sources)
                }
            } catch {
                await MainActor.run {
                    guard attachmentPresentationIdentity == owner else { return }
                    store.taskAttachmentErrorMessage = APIError.userFacingMessage(for: error)
                }
            }
        }
    }

    private func handlePhotoPickerItems(_ items: [PhotosPickerItem], owner: String, intent: UUID) async {
        defer { if attachmentPresentationIdentity == owner, attachmentPickerIntent == intent { selectedPhotoItems = [] } }
        guard attachmentPresentationIdentity == owner, attachmentPickerIntent == intent, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
        do {
            var sources: [StagedAttachmentUpload] = []
            for item in items {
                guard accessPolicy.effectiveAttachmentAccess == .allowed else { return }
                let preferredType = item.supportedContentTypes.first ?? .data
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                guard attachmentPresentationIdentity == owner, attachmentPickerIntent == intent else { return }
                let fileName = "Photo-\(UUID().uuidString).\(preferredType.preferredFilenameExtension ?? "dat")"
                sources.append(try StagedAttachmentUpload(
                    data: data,
                    fileName: fileName,
                    contentType: preferredType.preferredMIMEType ?? "application/octet-stream"
                ))
            }
            guard attachmentPresentationIdentity == owner, attachmentPickerIntent == intent, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
            store.startStagedAttachmentUploads(sources)
        } catch {
            guard attachmentPresentationIdentity == owner, attachmentPickerIntent == intent else { return }
            store.taskAttachmentErrorMessage = APIError.userFacingMessage(for: error)
        }
    }

    private func stageFileAttachment(_ sourceURL: URL) throws -> StagedAttachmentUpload {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let values = try sourceURL.resourceValues(forKeys: [.contentTypeKey, .localizedNameKey])
        let fileName = values.localizedName ?? sourceURL.lastPathComponent
        let contentType = values.contentType?.preferredMIMEType
            ?? UTType(filenameExtension: sourceURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return try StagedAttachmentUpload(copying: sourceURL, fileName: fileName, contentType: contentType)
    }

    private func dismissPreview() {
        previewFile?.discard()
        previewFile = nil
    }

    private func previewAttachment(_ attachment: TaskAttachment) {
        guard accessPolicy.effectiveAttachmentAccess == .allowed,
              preparingAttachmentActionId == nil else { return }
        let owner = attachmentPresentationIdentity, action = UUID()
        preparingAttachmentActionId = attachment.id; attachmentActionIdentity = action
        store.attachmentCatalogViewport.pin(attachment.id, active: true)
        Task {
            guard attachmentPresentationIdentity == owner, attachmentActionIdentity == action else { return }
            defer { if attachmentActionIdentity == action { preparingAttachmentActionId = nil; store.attachmentCatalogViewport.pin(attachment.id, active: false) } }
            let file = await store.downloadAttachmentToTemporaryFile(attachment)
            guard attachmentPresentationIdentity == owner, attachmentActionIdentity == action, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
            previewFile?.discard()
            previewFile = file
        }
    }

    private func shareAttachment(_ attachment: TaskAttachment) {
        guard accessPolicy.effectiveAttachmentAccess == .allowed,
              preparingAttachmentActionId == nil else { return }
        let owner = attachmentPresentationIdentity, action = UUID()
        preparingAttachmentActionId = attachment.id; attachmentActionIdentity = action
        store.attachmentCatalogViewport.pin(attachment.id, active: true)
        Task {
            guard attachmentPresentationIdentity == owner, attachmentActionIdentity == action else { return }
            defer { if attachmentActionIdentity == action { preparingAttachmentActionId = nil; store.attachmentCatalogViewport.pin(attachment.id, active: false) } }
            if let file = await store.downloadAttachmentToTemporaryFile(attachment) {
                guard attachmentPresentationIdentity == owner, attachmentActionIdentity == action, accessPolicy.effectiveAttachmentAccess == .allowed else { return }
                shareItem = file
            }
        }
    }
}

private struct AttachmentUploadRowView: View {
    var row: TaskAttachmentUploadRow
    var canRetry = true
    var cancel: () -> Void
    var retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 6) {
                Text(row.fileName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(row.status == .failed ? .red : .secondary)
                if row.status == .uploading {
                    ProgressView(value: row.progress)
                }
                if let errorMessage = row.errorMessage, row.status == .failed {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            switch row.status {
            case .queued, .uploading, .verifying:
                Button(role: .cancel, action: cancel) {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
            case .failed:
                Button(action: retry) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Retry upload")
                .accessibilityIdentifier("attachment-retry-upload")
                .disabled(!canRetry)
            case .complete, .canceled:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
    }

    private var iconName: String {
        switch row.status {
        case .queued:
            "clock"
        case .uploading:
            "arrow.up.circle"
        case .verifying:
            "checkmark.seal"
        case .complete:
            "checkmark.circle"
        case .failed:
            "exclamationmark.triangle"
        case .canceled:
            "xmark.circle"
        }
    }

    private var iconColor: Color {
        switch row.status {
        case .failed:
            .red
        case .complete:
            .green
        case .canceled:
            .secondary
        default:
            .accentColor
        }
    }

    private var statusText: String {
        switch row.status {
        case .queued:
            "Queued · \(AttachmentSize.label(row.sizeBytes))"
        case .uploading:
            row.progress > 0 ? "Uploading \(Int(row.progress * 100))%" : "Uploading..."
        case .verifying:
            "Verifying upload"
        case .complete:
            "Uploaded"
        case .failed:
            "Upload failed"
        case .canceled:
            "Canceled"
        }
    }
}

private struct TaskAttachmentRowView: View {
    var attachment: TaskAttachment
    var isPreparingDownload: Bool
    var preview: () -> Void
    var share: () -> Void
    var delete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: preview) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: iconName)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(attachment.displayName)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                            .foregroundStyle(.primary)
                        HStack(spacing: 6) {
                            Text(AttachmentSize.label(attachment.sizeBytes))
                            if let completedAt = attachment.completedAt ?? attachment.createdAt {
                                Text("·")
                                Text(completedAt.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(isPreparingDownload)

            Spacer()

            Menu {
                Button(action: preview) {
                    Label("Preview", systemImage: "eye")
                }
                #if os(iOS)
                Button(action: share) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                #endif
                Button(role: .destructive, action: delete) {
                    Label("Delete", systemImage: "trash")
                }
            } label: {
                ZStack {
                    if isPreparingDownload {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isPreparingDownload)
        }
        .padding(.vertical, 4)
    }

    private var iconName: String {
        let type = attachment.contentType?.lowercased() ?? ""
        if type.hasPrefix("image/") { return "photo" }
        if type.hasPrefix("video/") { return "video" }
        if type.contains("pdf") { return "doc.richtext" }
        return "doc"
    }
}

#if os(iOS)
private struct AttachmentShareSheet: UIViewControllerRepresentable {
    let file: AttachmentPreviewFile

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        // A share extension can still be reading after the sheet leaves the view hierarchy.
        controller.completionWithItemsHandler = { [file] _, _, _, _ in
            withExtendedLifetime(file) {}
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

private struct HostedStepReorderSheet: View {
    let ownerIdentity: String
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let viewport = store.stepOrderCatalogViewport
        let renderedWindow = viewport.window
        NavigationStack {
            List {
                Text("Move items up or down in the complete checklist. Scroll or use Previous and More to reach other items.")
                    .foregroundStyle(.secondary)
                ForEach(viewport.items) { step in
                    HStack {
                        Text(step.title.isEmpty ? "Untitled checklist item" : step.title)
                        Spacer()
                        Button { move(step, direction: -1, window: renderedWindow) } label: { Image(systemName: "arrow.up").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Move \(step.title) up")
                        Button { move(step, direction: 1, window: renderedWindow) } label: { Image(systemName: "arrow.down").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Move \(step.title) down")
                    }
                    .disabled(store.isEditorStepMutationBusy || viewport.isLoading)
                    .onScrollVisibilityChange(threshold: 0.01) { visible in
                        guard store.stepOwnerIdentity == ownerIdentity, viewport.window === renderedWindow else { return }
                        viewport.setVisible(step.id, visible: visible)
                    }
                    .onDisappear {
                        guard store.stepOwnerIdentity == ownerIdentity, viewport.window === renderedWindow else { return }
                        viewport.setVisible(step.id, visible: false)
                    }
                }
                if let message = viewport.errorMessage { Text(message).foregroundStyle(.secondary) }
                HStack {
                    Button("Previous") { page(forward: false, window: renderedWindow) }.disabled(viewport.window?.hasEarlier != true)
                    Button("More") { page(forward: true, window: renderedWindow) }.disabled(viewport.window?.hasMore != true)
                    Button("Refresh") { Task { @MainActor in
                        guard store.stepOwnerIdentity == ownerIdentity else { return }
                        await store.loadEditorStepOrder()
                    } }
                }.frame(minHeight: 44)
            }
            .navigationTitle("Reorder Checklist")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .onChange(of: store.stepOwnerIdentity) { dismiss() }
        .task(id: ownerIdentity) {
            guard store.stepOwnerIdentity == ownerIdentity else { return }
            await store.loadEditorStepOrder()
        }
        .onDisappear {
            guard store.stepOwnerIdentity == ownerIdentity else { return }
            viewport.close()
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 560, maximumWidth: 760,
            minimumHeight: 360, idealHeight: 520, maximumHeight: 760)
    }

    private func move(_ step: TaskStep, direction: Int, window: AgendaItemWindow<TaskStep>?) {
        Task { @MainActor in
            guard store.stepOwnerIdentity == ownerIdentity, store.stepOrderCatalogViewport.window === window else { return }
            _ = await store.positionEditorStep(step, direction: direction, inOrderSheet: true)
        }
    }
    private func page(forward: Bool, window: AgendaItemWindow<TaskStep>?) {
        Task { @MainActor in
            guard store.stepOwnerIdentity == ownerIdentity, store.stepOrderCatalogViewport.window === window else { return }
            if forward { await store.stepOrderCatalogViewport.next() } else { await store.stepOrderCatalogViewport.previous() }
        }
    }
}

private struct StepReorderSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    var taskId: Int
    var onSave: ([TaskStep]) -> Void
    @State private var orderedSteps: [TaskStep]
    @State private var isSaving = false

    private var canSave: Bool {
        !isSaving && orderedSteps.count > 1 && orderedSteps.allSatisfy { $0.id > 0 }
    }

    init(taskId: Int, steps: [TaskStep], onSave: @escaping ([TaskStep]) -> Void) {
        self.taskId = taskId
        self.onSave = onSave
        _orderedSteps = State(initialValue: steps)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(orderedSteps) { step in
                        StepReorderRow(step: step)
                    }
                    .onMove { source, destination in
                        orderedSteps.move(fromOffsets: source, toOffset: destination)
                        normalizePositions()
                    }
                } header: {
                    Text("\(orderedSteps.count) checklist items")
                } footer: {
                    Text("Drag checklist items into the order you want them completed.")
                }
            }
            .modifier(StepReorderListChrome())
            .modifier(StepReorderContentMargins(platform: platform))
            .navigationTitle("Reorder Checklist")
            .modifier(StepReorderNavigationChrome())
            .safeAreaInset(edge: .bottom) {
                if !platform.isDesktop {
                    StepReorderActionBar(
                        canSave: canSave,
                        isSaving: isSaving,
                        cancel: { dismiss() },
                        save: saveOrder
                    )
                }
            }
            .toolbar {
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        saveOrder()
                    } label: {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Save Order")
                        }
                    }
                    .disabled(!canSave)
                }
                #endif
            }
        }
    }

    private func normalizePositions() {
        for index in orderedSteps.indices {
            orderedSteps[index].position = index
        }
    }

    private func saveOrder() {
        guard canSave else { return }
        isSaving = true
        Task {
            normalizePositions()
            await store.reorderSteps(taskId: taskId, orderedSteps: orderedSteps)
            onSave(store.selectedTaskSteps)
            isSaving = false
            dismiss()
        }
    }
}

private struct StepReorderActionBar: View {
    var canSave: Bool
    var isSaving: Bool
    var cancel: () -> Void
    var save: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: cancel) {
                Text("Cancel")
                    .font(.headline)
                    .frame(minWidth: 88)
                    .padding(.vertical, 13)
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .background(.thinMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(.separator.opacity(0.28), lineWidth: 1)
            }

            Button(action: save) {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "checkmark")
                    }
                    Text("Save Order")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSave ? .white : .secondary)
            .background(canSave ? Color.accentColor : Color.secondary.opacity(0.18), in: Capsule())
            .disabled(!canSave)
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .stroke(.separator.opacity(0.22), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.20), radius: 20, y: 10)
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }
}

private struct StepReorderRow: View {
    var step: TaskStep

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: step.isComplete ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(step.isComplete ? .green : .secondary)
                .font(.headline)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(step.title.isEmpty ? "Untitled checklist item" : step.title)
                    .font(.body.weight(.medium))
                    .strikethrough(step.isComplete)
                    .foregroundStyle(step.isComplete ? .secondary : .primary)
                    .lineLimit(2)
                Text(step.isComplete ? "Complete" : "Open")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct StepReorderContentMargins: ViewModifier {
    var platform: KTPlatformContext

    func body(content: Content) -> some View {
        if platform.isDesktop {
            content
        } else {
            content.contentMargins(.bottom, 92, for: .scrollContent)
        }
    }
}

private struct StepReorderListChrome: ViewModifier {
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

private struct StepReorderNavigationChrome: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        content
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

enum TaskEditorDestructiveAction: Equatable {
    case archive
    case delete

    var title: String {
        switch self {
        case .archive:
            return "Archive task?"
        case .delete:
            return "Delete task?"
        }
    }

    var buttonTitle: String {
        switch self {
        case .archive:
            return "Archive Task"
        case .delete:
            return "Delete Task"
        }
    }

    var progressTitle: String {
        switch self {
        case .archive:
            return "Archiving..."
        case .delete:
            return "Deleting..."
        }
    }

    var failureMessage: String {
        switch self {
        case .archive:
            return "Task could not be archived. Try again."
        case .delete:
            return "Task could not be deleted. Try again."
        }
    }

    func message(for task: KanbanTask) -> String {
        let title = task.title.isEmpty ? "Untitled task" : task.title
        switch self {
        case .archive:
            return "\"\(title)\" will be hidden from active task views."
        case .delete:
            return "\"\(title)\" will be permanently deleted. This cannot be undone."
        }
    }
}

enum TaskReminderOption: String, CaseIterable, Identifiable {
    case none
    case atDueTime
    case fiveMinutes
    case fifteenMinutes
    case thirtyMinutes
    case oneHour
    case oneDay
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none:
            "None"
        case .atDueTime:
            "At due time"
        case .fiveMinutes:
            "5 minutes before"
        case .fifteenMinutes:
            "15 minutes before"
        case .thirtyMinutes:
            "30 minutes before"
        case .oneHour:
            "1 hour before"
        case .oneDay:
            "1 day before"
        case .custom:
            "Custom reminder"
        }
    }

    var minutes: Int? {
        switch self {
        case .none:
            nil
        case .atDueTime:
            0
        case .fiveMinutes:
            5
        case .fifteenMinutes:
            15
        case .thirtyMinutes:
            30
        case .oneHour:
            60
        case .oneDay:
            1_440
        case .custom:
            nil
        }
    }

    static func options(for minutes: Int?) -> [TaskReminderOption] {
        let selected = option(for: minutes)
        let standard = allCases.filter { $0 != .custom }
        return selected == .custom ? standard + [.custom] : standard
    }

    static func option(for minutes: Int?) -> TaskReminderOption {
        switch minutes {
        case nil:
            .none
        case 0:
            .atDueTime
        case 5:
            .fiveMinutes
        case 15:
            .fifteenMinutes
        case 30:
            .thirtyMinutes
        case 60:
            .oneHour
        case 1_440:
            .oneDay
        default:
            .custom
        }
    }
}

private struct OptionalDateRow: View {
    var title: String
    @Binding var date: Date?
    var dateOnly = false
    var suggestedDate: () -> Date = { Date() }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: Binding(get: { date != nil }, set: { isOn in
                date = isOn ? (date ?? suggestedDate()) : nil
            }))
            if dateOnly, let due = Binding($date) {
                // The picker edits the wire calendar day, never a local midnight instant.
                DatePicker("All day", selection: Binding(get: { due.wrappedValue }, set: {
                    due.wrappedValue = TaskDateDefaults.utcCalendar.startOfDay(for: $0)
                }), displayedComponents: .date)
                .environment(\.timeZone, .gmt)
            } else if date != nil {
                #if os(macOS)
                MacDateTimeField(
                    title: "\(title) date and time",
                    date: Binding($date, replacingNilWith: Date())
                )
                .frame(width: MacDateTimeField.preferredWidth, height: MacDateTimeField.rowHeight)
                #else
                DatePicker(title, selection: Binding($date, replacingNilWith: Date()), displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                #endif
            }
        }
    }
}

#if os(macOS)
struct MacDateTimeField: NSViewRepresentable {
    static let preferredWidth: CGFloat = 320
    static let rowHeight: CGFloat = 44

    var title: String
    @Binding var date: Date

    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator {
        Coordinator(date: $date)
    }

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView()
        configure(container.datePicker, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: ContainerView, context: Context) {
        context.coordinator.date = $date
        configure(container.datePicker, coordinator: context.coordinator)
        if abs(container.datePicker.dateValue.timeIntervalSince(date)) > 0.000_5 {
            container.datePicker.dateValue = date
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: ContainerView,
        context: Context
    ) -> CGSize? {
        CGSize(width: Self.preferredWidth, height: Self.rowHeight)
    }

    func configure(_ picker: NSDatePicker, coordinator: Coordinator) {
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerMode = .single
        picker.datePickerElements = [.yearMonthDay, .hourMinute]
        picker.isContinuous = true
        picker.locale = locale
        picker.calendar = calendar
        picker.timeZone = timeZone
        picker.isEnabled = isEnabled
        picker.target = coordinator
        picker.action = #selector(Coordinator.dateChanged(_:))
        picker.setAccessibilityLabel(title)
    }

    final class ContainerView: NSView {
        let datePicker = NSDatePicker()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            datePicker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(datePicker)
            NSLayoutConstraint.activate([
                datePicker.leadingAnchor.constraint(equalTo: leadingAnchor),
                datePicker.trailingAnchor.constraint(equalTo: trailingAnchor),
                datePicker.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            nil
        }

        override var intrinsicContentSize: NSSize {
            NSSize(width: MacDateTimeField.preferredWidth, height: MacDateTimeField.rowHeight)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let hitView = super.hitTest(point)
            return hitView === self ? datePicker : hitView
        }
    }

    final class Coordinator: NSObject {
        var date: Binding<Date>

        init(date: Binding<Date>) {
            self.date = date
        }

        @objc func dateChanged(_ sender: NSDatePicker) {
            let nextDate = sender.dateValue
            guard abs(nextDate.timeIntervalSince(date.wrappedValue)) > 0.000_5 else {
                return
            }
            date.wrappedValue = nextDate
        }
    }
}
#endif

private struct TagCatalogPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    var tags: [TaskTag]
    @Binding var selectedTags: [String]
    @State private var query = ""

    private var filteredTags: [TaskTag] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return tags }
        return tags.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        NavigationStack {
            catalogContent
            .navigationTitle("Add from Catalog")
            .ktInlineNavigationTitle()
            #if os(iOS)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search tags")
            #else
            .searchable(text: $query, prompt: "Search tags")
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 480,
            idealWidth: 600,
            maximumWidth: 760,
            minimumHeight: 420,
            idealHeight: 580,
            maximumHeight: 820
        )
    }

    @ViewBuilder
    private var catalogContent: some View {
        if platform.isDesktop {
            ScrollView {
                KTDesktopSectionSurface {
                    Text("Catalog tags")
                        .font(.headline)
                    catalogRows
                }
                .frame(maxWidth: 600)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Color.ktGroupedBackground)
        } else {
            List {
                Section("Catalog tags") {
                    catalogRows
                }
            }
        }
    }

    @ViewBuilder
    private var catalogRows: some View {
        if tags.isEmpty {
            ContentUnavailableView(
                "No catalog tags",
                systemImage: "tag",
                description: Text("Create reusable tags from Manage tag catalog.")
            )
        } else if filteredTags.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ForEach(filteredTags) { tag in
                Button {
                    toggle(tag.name)
                } label: {
                    HStack(spacing: 12) {
                        TagChip(name: tag.name, color: ColorParser.resolvedColor(hex: tag.colorHex))
                        Spacer(minLength: 12)
                        if isSelected(tag.name) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelected(tag.name) ? "Remove \(tag.name)" : "Add \(tag.name)")
            }
        }
    }

    private func isSelected(_ name: String) -> Bool {
        selectedTags.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func toggle(_ name: String) {
        if isSelected(name) {
            selectedTags.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        } else {
            selectedTags.append(name)
        }
    }
}

private struct CreateTaskTagSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    var onCreate: (TaskTag) -> Void
    @State private var name = ""
    @State private var colorHex = "#0C66E4"
    @State private var customColor = ColorParser.color(hex: "#0C66E4")
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var nameFieldWindowFrame = CGRect.null
    @FocusState private var isNameFocused: Bool

    var body: some View {
        NavigationStack {
            createTagContent
            .navigationTitle("Create Tag")
            .ktInlineNavigationTitle()
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .background(tagKeyboardDismissInstaller)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismissTagKeyboard()
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismissTagKeyboard()
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("Create")
                        }
                    }
                    .disabled(isSaving || trimmedName.isEmpty)
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
                }
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismissTagKeyboard()
                    }
                }
                #endif
            }
            .onChange(of: colorHex) { _, next in
                customColor = ColorParser.color(hex: next)
            }
            .task {
                guard platform.isDesktop else { return }
                await Task.yield()
                isNameFocused = true
            }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 520,
            idealWidth: 600,
            maximumWidth: 700,
            minimumHeight: 400,
            idealHeight: 460,
            maximumHeight: 620
        )
    }

    @ViewBuilder
    private var createTagContent: some View {
        if platform.isDesktop {
            ScrollView {
                KTDesktopSectionSurface {
                    Text("New tag")
                        .font(.headline)
                    editorFields
                    if let errorMessage {
                        Divider()
                        Text(errorMessage)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: 560)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Color.ktGroupedBackground)
        } else {
            List {
                Section("New tag") {
                    editorFields
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private var editorFields: some View {
        TagEditorFields(
            name: $name,
            colorHex: $colorHex,
            customColor: $customColor,
            isNameFocused: $isNameFocused,
            onNameFrameChange: updateNameFieldFrame
        ) {
            if platform.isDesktop {
                save()
            } else {
                dismissTagKeyboard()
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateNameFieldFrame(_ frame: CGRect) {
        guard frame != nameFieldWindowFrame else { return }
        nameFieldWindowFrame = frame
    }

    @ViewBuilder
    private var tagKeyboardDismissInstaller: some View {
        #if os(iOS)
        TagKeyboardDismissInstaller(
            isEnabled: isNameFocused,
            protectedFrame: nameFieldWindowFrame
        ) {
            dismissTagKeyboard()
        }
        #else
        EmptyView()
        #endif
    }

    private func dismissTagKeyboard() {
        isNameFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func save() {
        guard !trimmedName.isEmpty, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        let tag = TaskTag(
            id: 0,
            workspaceId: nil,
            name: trimmedName,
            normalizedName: nil,
            colorHex: ColorParser.normalizedHex(colorHex),
            createdAt: nil,
            updatedAt: nil
        )
        Task {
            let saved = await store.saveTag(tag)
            await MainActor.run {
                isSaving = false
                if let saved {
                    onCreate(saved)
                    dismiss()
                } else {
                    errorMessage = store.errorMessage ?? "Tag could not be created. Try again."
                }
            }
        }
    }
}

struct TagsDesktopLayoutPolicy: Equatable, Sendable {
    let maximumContentWidth: CGFloat
    let horizontalPadding: CGFloat

    static let catalogRowHeight: CGFloat = 44
    static let catalogCornerRadius: CGFloat = 10

    static func resolve(for width: CGFloat) -> TagsDesktopLayoutPolicy {
        TagsDesktopLayoutPolicy(
            maximumContentWidth: 1_600,
            horizontalPadding: width < 640 ? 16 : (width < 1_200 ? 24 : 32)
        )
    }

    static func preferredCatalogHeight(rowCount: Int) -> CGFloat {
        CGFloat(max(0, rowCount)) * catalogRowHeight + 2
    }

    func catalogWidth(for availableWidth: CGFloat) -> CGFloat {
        max(
            0,
            min(maximumContentWidth, availableWidth) - (horizontalPadding * 2)
        )
    }
}

nonisolated enum TagCatalogRowVisibility {
    static func isVisible(_ frame: CGRect, in viewport: CGRect) -> Bool {
        guard !frame.isNull, !viewport.isNull,
              frame.width > 0, frame.height > 0,
              viewport.width > 0, viewport.height > 0 else { return false }
        let intersection = frame.intersection(viewport)
        return !intersection.isNull && intersection.width > 0 && intersection.height > 0
    }
}

struct TagsPresentationPolicy: Equatable, Sendable {
    static func usesBoundedSheet(showsDoneButton: Bool) -> Bool {
        showsDoneButton
    }
}

private struct TagsSheetSizingModifier: ViewModifier {
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.ktAdaptiveSheetSizing(
                minimumWidth: 520,
                idealWidth: 680,
                maximumWidth: 860,
                minimumHeight: 520,
                idealHeight: 720,
                maximumHeight: 980
            )
        } else {
            content
        }
    }
}

struct TagCatalogPresentation: Equatable, Sendable {
    enum ContentState: Equatable, Sendable {
        case loading
        case catalog
        case empty
        case noResults(query: String)
        case unavailable(message: String)
    }

    let state: ContentState
    let visibleTags: [TaskTag]
    let countText: String
    let showsRefreshProgress: Bool
    let warningMessage: String?

    static func resolve(
        catalog: [TaskTag],
        query: String,
        isLoading: Bool,
        errorMessage: String?
    ) -> TagCatalogPresentation {
        let sortedCatalog = catalog.sorted { left, right in
            let comparison = left.name.localizedStandardCompare(right.name)
            if comparison == .orderedSame {
                return left.id < right.id
            }
            return comparison == .orderedAscending
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleTags = trimmedQuery.isEmpty
            ? sortedCatalog
            : sortedCatalog.filter { $0.name.localizedStandardContains(trimmedQuery) }
        let totalCount = sortedCatalog.count
        let visibleCount = visibleTags.count
        let countText = trimmedQuery.isEmpty
            ? "\(totalCount) \(totalCount == 1 ? "tag" : "tags")"
            : "\(visibleCount) of \(totalCount) tags"

        if sortedCatalog.isEmpty {
            if isLoading {
                return TagCatalogPresentation(
                    state: .loading,
                    visibleTags: [],
                    countText: "Loading tags",
                    showsRefreshProgress: true,
                    warningMessage: nil
                )
            }
            if let errorMessage {
                return TagCatalogPresentation(
                    state: .unavailable(message: errorMessage),
                    visibleTags: [],
                    countText: "Tags unavailable",
                    showsRefreshProgress: false,
                    warningMessage: nil
                )
            }
            return TagCatalogPresentation(
                state: .empty,
                visibleTags: [],
                countText: "0 tags",
                showsRefreshProgress: false,
                warningMessage: nil
            )
        }

        if visibleTags.isEmpty, !trimmedQuery.isEmpty {
            return TagCatalogPresentation(
                state: .noResults(query: trimmedQuery),
                visibleTags: [],
                countText: countText,
                showsRefreshProgress: isLoading,
                warningMessage: errorMessage
            )
        }

        return TagCatalogPresentation(
            state: .catalog,
            visibleTags: visibleTags,
            countText: countText,
            showsRefreshProgress: isLoading,
            warningMessage: errorMessage
        )
    }
}

struct TagCatalogSelectionState: Equatable, Sendable {
    let query: String
    let selectedTagID: Int?
}

enum TagCatalogSelectionPolicy {
    static func reconciledSelection(
        _ selectedTagID: Int?,
        visibleTagIDs: [Int]
    ) -> Int? {
        guard let selectedTagID, visibleTagIDs.contains(selectedTagID) else {
            return nil
        }
        return selectedTagID
    }

    static func keyboardTargetID(
        selectedTagID: Int?,
        visibleTagIDs: [Int]
    ) -> Int? {
        reconciledSelection(selectedTagID, visibleTagIDs: visibleTagIDs)
    }

    static func revealSavedTag(
        _ tag: TaskTag,
        currentQuery: String
    ) -> TagCatalogSelectionState {
        let trimmedQuery = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = trimmedQuery.isEmpty || tag.name.localizedStandardContains(trimmedQuery)
            ? currentQuery
            : ""
        return TagCatalogSelectionState(query: query, selectedTagID: tag.id)
    }
}

struct TagsView: View {
    var usesExistingNavigation = false
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    var usesEditorWorkspace = false
    var showsDoneButton = false
    @State private var name = ""
    @State private var colorHex = "#0C66E4"
    @State private var customColor = ColorParser.color(hex: "#0C66E4")
    @State private var editingTag: TaskTag?
    @State private var tagPendingDelete: TaskTag?
    @State private var isCreateTagPresented = false
    @State private var query = ""
    @State private var selectedTagID: Int?
    @State private var busyTagID: Int?
    @State private var isRefreshingCatalog = false
    @State private var catalogOperationError: String?
    @State private var standaloneOwner = TaskEditorTagCatalogViewport()
    @State private var standaloneCreateDraft = EditorTagEditDraft()
    @State private var catalogScrollID: Int?
    @State private var nameFieldWindowFrame = CGRect.null
    @FocusState private var isNameFocused: Bool
    #if os(macOS)
    @FocusState private var isDesktopCatalogFocused: Bool
    #endif

    private var catalog: [TaskTag] {
        if usesHostedStandalone {
            guard standaloneOwner.contextIdentity == standaloneContext else { return [] }
            return standaloneOwner.catalog.window?.items ?? []
        }
        return usesEditorWorkspace ? store.editorTagCatalog : store.tagCatalog
    }

    private var usesHostedStandalone: Bool { !usesEditorWorkspace && store.usesBoundedDiscoveryCatalogs }
    private var standaloneContext: String {
        "\(store.hostedTagOwnerIdentity ?? "local"):\(store.selectedWorkspaceId)"
    }

    @ViewBuilder var body: some View {
        if usesEditorWorkspace, store.usesBoundedEditorCatalogs {
            EditorTagsCatalogView()
        } else {
            legacyBody
                .task(id: Data("\(standaloneContext):\(query)".utf8)) {
                    guard usesHostedStandalone else { return }
                    store.configureStandaloneTagCatalog(standaloneOwner)
                    _ = await standaloneOwner.loadCatalog(query: query)
                }
                .onChange(of: standaloneContext) { _, _ in
                    editingTag = nil; tagPendingDelete = nil; selectedTagID = nil; catalogScrollID = nil
                    busyTagID = nil; isRefreshingCatalog = false; catalogOperationError = nil
                }
                .onDisappear {
                    if editingTag == nil && !isCreateTagPresented { standaloneOwner.close() }
                }
        }
    }

    private var legacyBody: some View {
        PageNavigationContainer(usesExistingNavigation: usesExistingNavigation) {
            searchableTagsContent
                .navigationTitle("Tags")
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                .background(tagKeyboardDismissInstaller)
                #endif
                .toolbar {
                    if platform.isDesktop {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                standaloneCreateDraft.choose(nil)
                                isCreateTagPresented = true
                            } label: {
                                Label("New Tag", systemImage: "plus")
                            }
                            .help("Create a new tag")
                        }
                    }

                    if showsDoneButton {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                dismissTagKeyboard()
                                dismiss()
                            }
                        }
                    }
                    // TagEditorFields already provides the native Done return
                    // key and onSubmit dismissal. A duplicate keyboard toolbar
                    // triggers an invalid InputAccessoryBar frame on iOS 27.
                }
                .onChange(of: colorHex) { _, next in
                    customColor = ColorParser.color(hex: next)
                }
                .onChange(of: desktopPresentation.visibleTags.map(\.id)) { _, visibleTagIDs in
                    guard !usesHostedStandalone else { return }
                    selectedTagID = TagCatalogSelectionPolicy.reconciledSelection(
                        selectedTagID,
                        visibleTagIDs: visibleTagIDs
                    )
                }
                .sheet(isPresented: $isCreateTagPresented) {
                    if usesHostedStandalone {
                        EditorTagDraftSheet(title: "Create Tag", draft: standaloneCreateDraft, owner: standaloneOwner,
                            retry: { await retryStandaloneCatalog() }) { revealAndSelect($0) }
                    } else {
                        CreateTaskTagSheet { tag in revealAndSelect(tag) }
                    }
                }
                .sheet(item: $editingTag) { tag in
                    if usesHostedStandalone {
                        EditorTagDraftSheet(title: "Edit Tag", draft: standaloneOwner.editor, owner: standaloneOwner,
                            retry: { await retryStandaloneCatalog() }) { revealAndSelect($0) }
                    } else {
                        TagEditSheet(tag: tag) { savedTag in revealAndSelect(savedTag) }
                    }
                }
            #if os(macOS)
            .alert(
                deleteAlertTitle,
                isPresented: Binding(
                    get: { tagPendingDelete != nil },
                    set: { if !$0 { tagPendingDelete = nil } }
                ),
                presenting: tagPendingDelete
            ) { tag in
                Button("Delete", role: .destructive) {
                    delete(tag)
                }
                Button("Cancel", role: .cancel) {
                    tagPendingDelete = nil
                }
            } message: { _ in
                Text("This tag will be removed from every task that uses it. This can’t be undone.")
            }
            #else
            .confirmationDialog(
                "Delete tag?",
                isPresented: Binding(
                    get: { tagPendingDelete != nil },
                    set: { if !$0 { tagPendingDelete = nil } }
                ),
                presenting: tagPendingDelete
            ) { tag in
                Button("Delete \(tag.name)", role: .destructive) {
                    delete(tag)
                }
                Button("Cancel", role: .cancel) {
                    tagPendingDelete = nil
                }
            } message: { tag in
                Text("This removes \(tag.name) from tasks that use it.")
            }
            #endif
        }
        .modifier(
            TagsSheetSizingModifier(
                isEnabled: TagsPresentationPolicy.usesBoundedSheet(
                    showsDoneButton: showsDoneButton
                )
            )
        )
    }

    @ViewBuilder
    private var searchableTagsContent: some View {
        #if os(macOS)
        tagsContent
            .searchable(text: $query, placement: .toolbar, prompt: "Search Tags")
        #else
        tagsContent
        #endif
    }

    @ViewBuilder
    private var tagsContent: some View {
        #if os(macOS)
        GeometryReader { geometry in
            let layout = TagsDesktopLayoutPolicy.resolve(for: geometry.size.width)
            let presentation = desktopPresentation

            VStack(alignment: .leading, spacing: 12) {
                desktopCatalogHeader(presentation)
                if let warningMessage = presentation.warningMessage {
                    desktopCatalogWarning(warningMessage)
                }
                desktopCatalogBody(presentation)
            }
            .frame(
                width: layout.catalogWidth(for: geometry.size.width),
                alignment: .top
            )
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, layout.horizontalPadding)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        List {
            Section("New tag") {
                newTagContent
            }
            Section("Catalog") {
                catalogContent
                catalogPageEdges
            }
        }
        .scrollPosition(id: $catalogScrollID)
        .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.01, observeCatalogRows)
        #endif
    }

    private var desktopPresentation: TagCatalogPresentation {
        if usesHostedStandalone {
            let isCurrent = standaloneOwner.contextIdentity == standaloneContext
            let window = isCurrent ? standaloneOwner.catalog.window : nil
            let error = isCurrent ? standaloneOwner.errorMessage : nil
            let state: TagCatalogPresentation.ContentState
            if catalog.isEmpty {
                if window?.isLoading == true || window == nil && error == nil { state = .loading }
                else if let error { state = .unavailable(message: error) }
                else { state = query.isEmpty ? .empty : .noResults(query: query) }
            } else { state = .catalog }
            return TagCatalogPresentation(state: state, visibleTags: catalog,
                countText: window.map { "\($0.totalCount) \($0.totalCount == 1 ? "tag" : "tags")" } ?? "Loading tags",
                showsRefreshProgress: window?.isLoading == true, warningMessage: error)
        }
        return TagCatalogPresentation.resolve(
            catalog: catalog,
            query: query,
            isLoading: scopedCatalogIsLoading || isRefreshingCatalog,
            errorMessage: scopedCatalogErrorMessage
        )
    }

    private var scopedCatalogIsLoading: Bool {
        if usesHostedStandalone {
            return standaloneOwner.contextIdentity != standaloneContext
                || standaloneOwner.catalog.window == nil && standaloneOwner.errorMessage == nil
                || standaloneOwner.catalog.window?.isLoading == true
        }
        if usesEditorWorkspace, store.usesBoundedEditorCatalogs {
            return store.isEditorWorkspaceMetadataLoading
        }
        return store.isLoading
    }

    private var scopedCatalogErrorMessage: String? {
        if usesHostedStandalone {
            return standaloneOwner.contextIdentity == standaloneContext ? standaloneOwner.errorMessage : nil
        }
        if let catalogOperationError {
            return catalogOperationError
        }
        if usesEditorWorkspace, store.usesBoundedEditorCatalogs {
            return store.editorWorkspaceMetadataError
        }
        return store.errorMessage
    }

    private var deleteAlertTitle: String {
        guard let tagPendingDelete else { return "Delete tag?" }
        return "Delete “\(tagPendingDelete.name)”?"
    }

    #if os(macOS)
    private func desktopCatalogHeader(_ presentation: TagCatalogPresentation) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Tag catalog")
                .font(.title3.weight(.semibold))
            Text(presentation.countText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            if presentation.showsRefreshProgress {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Refreshing tags")
            }
        }
    }

    private func desktopCatalogWarning(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
            Spacer(minLength: 12)
            Button("Try Again") {
                retryCatalog()
            }
            .disabled(isRefreshingCatalog)
        }
        .padding(10)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.orange.opacity(0.35), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func desktopCatalogBody(_ presentation: TagCatalogPresentation) -> some View {
        switch presentation.state {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading tags…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty:
            ContentUnavailableView {
                Label("No Tags", systemImage: "tag")
            } description: {
                Text("Create reusable labels for tasks in this workspace.")
            } actions: {
                Button("New Tag") {
                    standaloneCreateDraft.choose(nil)
                    isCreateTagPresented = true
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .noResults(let query):
            ContentUnavailableView.search(text: query)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unavailable(let message):
            ContentUnavailableView {
                Label("Tags Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") {
                    retryCatalog()
                }
                .disabled(isRefreshingCatalog)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .catalog:
            List(selection: $selectedTagID) {
                ForEach(presentation.visibleTags) { tag in
                    desktopCatalogRow(tag)
                        .id(tag.id)
                        .tag(tag.id)
                        .listRowInsets(
                            EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 4)
                        )
                        .contextMenu {
                            desktopTagCommands(tag)
                        }
                }
                catalogPageEdges
            }
            .scrollPosition(id: $catalogScrollID)
            .background {
                MacTagCatalogVisibilityObserver(tagIDs: presentation.visibleTags.map(\.id)) {
                    [context = standaloneContext] ids in
                    guard standaloneContext == context else { return }
                    observeCatalogRows(ids)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(
                idealHeight: TagsDesktopLayoutPolicy.preferredCatalogHeight(
                    rowCount: presentation.visibleTags.count
                ),
                maxHeight: TagsDesktopLayoutPolicy.preferredCatalogHeight(
                    rowCount: presentation.visibleTags.count
                )
            )
            .clipShape(
                RoundedRectangle(
                    cornerRadius: TagsDesktopLayoutPolicy.catalogCornerRadius,
                    style: .continuous
                )
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: TagsDesktopLayoutPolicy.catalogCornerRadius,
                    style: .continuous
                )
                .strokeBorder(.separator.opacity(0.7), lineWidth: 1)
                .allowsHitTesting(false)
            }
            .focused($isDesktopCatalogFocused)
            .onDeleteCommand {
                guard let selectedTag else { return }
                requestDelete(selectedTag)
            }
            .onKeyPress(.return) {
                guard let selectedTag else { return .ignored }
                openCatalogEditor(selectedTag)
                return .handled
            }
        }
    }

    private var selectedTag: TaskTag? {
        let visibleTags = desktopPresentation.visibleTags
        guard let selectedTagID = TagCatalogSelectionPolicy.keyboardTargetID(
            selectedTagID: selectedTagID,
            visibleTagIDs: visibleTags.map(\.id)
        ) else {
            return nil
        }
        return visibleTags.first { $0.id == selectedTagID }
    }

    private func desktopCatalogRow(_ tag: TaskTag) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(ColorParser.color(hex: tag.colorHex))
                .frame(width: 14, height: 14)
                .overlay {
                    Circle()
                        .stroke(.separator.opacity(0.65), lineWidth: 1)
                }
                .accessibilityHidden(true)

            Text(tag.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(tag.name)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(ColorParser.normalizedHex(tag.colorHex))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)

            if busyTagID == tag.id {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Deleting \(tag.name)")
            } else {
                Menu {
                    desktopTagCommands(tag)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("Actions for \(tag.name)")
            }
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .simultaneousGesture(
            TapGesture().onEnded {
                guard busyTagID != tag.id else { return }
                selectedTagID = tag.id
                isDesktopCatalogFocused = true
            }
        )
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                guard busyTagID != tag.id else { return }
                selectedTagID = tag.id
                openCatalogEditor(tag)
            }
        )
        .accessibilityLabel("\(tag.name), color \(ColorParser.normalizedHex(tag.colorHex))")
    }

    @ViewBuilder
    private func desktopTagCommands(_ tag: TaskTag) -> some View {
        Button {
            selectedTagID = tag.id
            openCatalogEditor(tag)
        } label: {
            Label("Edit", systemImage: "pencil")
        }
        .disabled(busyTagID != nil)

        Button(role: .destructive) {
            requestDelete(tag)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(busyTagID != nil)
    }
    #endif

    private func requestDelete(_ tag: TaskTag) {
        guard busyTagID == nil, !usesHostedStandalone || standaloneOwner.canWrite else { return }
        selectedTagID = tag.id
        tagPendingDelete = tag
    }

    private func openCatalogEditor(_ tag: TaskTag) {
        if usesHostedStandalone {
            guard standaloneOwner.canWrite else { return }
            standaloneOwner.selectForEditing(tag)
        }
        editingTag = tag
    }

    private func loadStandaloneCatalog(force: Bool) async -> Bool {
        let context = standaloneContext
        store.configureStandaloneTagCatalog(standaloneOwner)
        guard standaloneContext == context else { return false }
        if force, standaloneOwner.catalog.window != nil { return await standaloneOwner.refresh() }
        return await standaloneOwner.loadCatalog(query: query, force: force)
    }

    private func retryStandaloneCatalog() async -> UUID? {
        let context = standaloneContext
        store.configureStandaloneTagCatalog(standaloneOwner)
        let identity = standaloneOwner.ownerIdentity
        guard standaloneContext == context,
              await standaloneOwner.refresh(),
              standaloneContext == context, standaloneOwner.owns(identity) else { return nil }
        if standaloneOwner.catalog.window == nil {
            guard await standaloneOwner.loadCatalog(query: query, force: true),
                  standaloneContext == context, standaloneOwner.owns(identity) else { return nil }
        }
        return identity
    }

    @ViewBuilder private var catalogPageEdges: some View {
        if usesHostedStandalone, let window = standaloneOwner.catalog.window {
            HStack {
                if window.hasEarlier {
                    Button { queueCatalogNavigation(window, previous: true) } label: {
                        Text("Previous tags").frame(minWidth: 44, minHeight: 44)
                    }
                }
                Spacer()
                if window.hasMore {
                    Button { queueCatalogNavigation(window, previous: false) } label: {
                        Text("More tags").frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
    }

    private func observeCatalogRows(_ ids: [Int]) {
        guard usesHostedStandalone, let window = standaloneOwner.catalog.window,
              !window.isLoading, window.errorMessage == nil else { return }
        let rows = window.items, visible = Set(ids)
        let positions = rows.indices.filter { visible.contains(rows[$0].id) }
        window.visibleTaskID = positions.first.map { rows[$0].id }
        guard let first = positions.first, let last = positions.last else { return }
        let context = standaloneContext, owner = standaloneOwner.ownerIdentity, visibleID = window.visibleTaskID
        Task {
            guard standaloneContext == context, standaloneOwner.owns(owner),
                  standaloneOwner.catalog.window === window, window.visibleTaskID == visibleID else { return }
            if first < 10, window.hasEarlier { await standaloneOwner.continueCatalog(previous: true) }
            else if last >= rows.count - 15, window.hasMore { await standaloneOwner.continueCatalog(previous: false) }
        }
    }

    private func queueCatalogNavigation(_ window: AgendaItemWindow<TaskTag>, previous: Bool) {
        let context = standaloneContext, owner = standaloneOwner.ownerIdentity
        Task {
            guard standaloneContext == context, standaloneOwner.owns(owner),
                  standaloneOwner.catalog.window === window else { return }
            await standaloneOwner.continueCatalog(previous: previous)
        }
    }

    private func delete(_ tag: TaskTag) {
        guard busyTagID == nil, !usesHostedStandalone || standaloneOwner.canWrite else { return }
        let context = standaloneContext
        let isHosted = usesHostedStandalone, owner = standaloneOwner.ownerIdentity
        tagPendingDelete = nil
        busyTagID = tag.id
        catalogOperationError = nil

        Task { @MainActor in
            guard standaloneContext == context, busyTagID == tag.id,
                  !isHosted || standaloneOwner.owns(owner) else { return }
            let succeeded: Bool
            if isHosted {
                let deletion = EditorTagEditDraft()
                deletion.choose(tag)
                succeeded = await standaloneOwner.delete(deletion)
            } else { succeeded = await store.deleteTag(tag, removeFromTasks: true) }
            guard standaloneContext == context, !isHosted || standaloneOwner.owns(owner) else { return }
            if succeeded {
                catalogOperationError = nil
                if selectedTagID == tag.id {
                    selectedTagID = nil
                }
            } else {
                catalogOperationError = (usesHostedStandalone ? standaloneOwner.errorMessage : store.errorMessage)
                    ?? "The tag could not be deleted. Try again."
            }
            busyTagID = nil
        }
    }

    private func retryCatalog() {
        guard !isRefreshingCatalog else { return }
        let context = standaloneContext, owner = standaloneOwner.ownerIdentity, isHosted = usesHostedStandalone
        isRefreshingCatalog = true
        catalogOperationError = nil

        Task { @MainActor in
            guard standaloneContext == context, !isHosted || standaloneOwner.ownerIdentity == owner else { return }
            let succeeded: Bool
            if isHosted {
                guard let refreshedOwner = await retryStandaloneCatalog(), standaloneContext == context else {
                    guard standaloneContext == context else { return }
                    isRefreshingCatalog = false
                    return
                }
                succeeded = await standaloneOwner.reconcileDraftWrite(standaloneCreateDraft)
                guard standaloneContext == context, standaloneOwner.ownerIdentity == refreshedOwner else { return }
            } else if usesEditorWorkspace, store.usesBoundedEditorCatalogs {
                succeeded = await store.retryTaskEditorWorkspaceMetadata()
            } else {
                succeeded = await store.refresh()
            }

            guard standaloneContext == context else { return }
            if succeeded {
                catalogOperationError = nil
            } else {
                if usesHostedStandalone {
                    catalogOperationError = standaloneOwner.errorMessage ?? "Tags could not be refreshed. Try again."
                } else if usesEditorWorkspace, store.usesBoundedEditorCatalogs {
                    catalogOperationError = store.editorWorkspaceMetadataError
                        ?? "Tags could not be refreshed. Try again."
                } else {
                    catalogOperationError = store.errorMessage
                        ?? "Tags could not be refreshed. Try again."
                }
            }
            isRefreshingCatalog = false
        }
    }

    @ViewBuilder
    private var newTagContent: some View {
        TagEditorFields(
            name: Binding(get: { usesHostedStandalone ? standaloneCreateDraft.name : name },
                set: { if usesHostedStandalone { standaloneCreateDraft.updateName($0) } else { name = $0 } }),
            colorHex: Binding(get: { usesHostedStandalone ? standaloneCreateDraft.colorHex : colorHex },
                set: { if usesHostedStandalone { standaloneCreateDraft.updateColor($0) } else { colorHex = $0 } }),
            customColor: $customColor,
            isNameFocused: $isNameFocused,
            onNameFrameChange: updateNameFieldFrame
        ) {
            dismissTagKeyboard()
        }
        if usesHostedStandalone, let message = standaloneCreateDraft.writeAdmissionMessage(in: standaloneOwner.contextIdentity) {
            Text(message).foregroundStyle(.secondary)
            Button("Check tag save") { retryCatalog() }.disabled(isRefreshingCatalog || standaloneOwner.isWriting)
        }
        Button("Save tag") {
            dismissTagKeyboard()
            if usesHostedStandalone { saveStandaloneNewTag(); return }
            let tag = TaskTag(id: 0, workspaceId: nil, name: trimmedName, normalizedName: nil, colorHex: ColorParser.normalizedHex(colorHex), createdAt: nil, updatedAt: nil)
            Task {
                if let saved = await store.saveTag(tag) {
                    await MainActor.run {
                        revealAndSelect(saved)
                        resetNewTagForm()
                    }
                }
            }
        }
        .disabled(usesHostedStandalone ? !standaloneOwner.canWrite
            || !standaloneCreateDraft.canSave(in: standaloneOwner.contextIdentity)
            || standaloneCreateDraft.request.name.isEmpty : trimmedName.isEmpty)
    }

    private func saveStandaloneNewTag() {
        let context = standaloneContext, owner = standaloneOwner.ownerIdentity
        let selection = standaloneCreateDraft.selectionIdentity, intent = standaloneCreateDraft.intentIdentity
        Task {
            guard standaloneContext == context, standaloneOwner.owns(owner),
                  standaloneCreateDraft.canSave(in: standaloneOwner.contextIdentity),
                  standaloneCreateDraft.selectionIdentity == selection,
                  standaloneCreateDraft.intentIdentity == intent else { return }
            guard let saved = await standaloneOwner.saveDraft(standaloneCreateDraft),
                  standaloneContext == context, standaloneOwner.owns(owner),
                  standaloneCreateDraft.selectionIdentity == selection,
                  standaloneCreateDraft.intentIdentity == intent else { return }
            revealAndSelect(saved)
            standaloneCreateDraft.choose(nil)
            customColor = ColorParser.color(hex: standaloneCreateDraft.colorHex)
        }
    }

    @ViewBuilder
    private var catalogContent: some View {
        if usesHostedStandalone, scopedCatalogIsLoading {
            ProgressView("Loading tags")
        }
        if usesHostedStandalone, let message = scopedCatalogErrorMessage {
            Text(message).foregroundStyle(.secondary)
            Button("Try Again") { retryCatalog() }.disabled(isRefreshingCatalog || standaloneOwner.isWriting)
        } else if catalog.isEmpty, !scopedCatalogIsLoading {
            Text("No tags yet")
                .foregroundStyle(.secondary)
        }
        ForEach(catalog) { tag in
            HStack(spacing: 8) {
                Button {
                    openCatalogEditor(tag)
                } label: {
                    HStack(spacing: 10) {
                        TagChip(name: tag.name, color: ColorParser.resolvedColor(hex: tag.colorHex))
                        Spacer(minLength: 12)
                        Image(systemName: "pencil")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit tag \(tag.name)")

                Button(role: .destructive) {
                    requestDelete(tag)
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete tag \(tag.name)")
            }
            .id(tag.id)
            .disabled(usesHostedStandalone && !standaloneOwner.canWrite)
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resetNewTagForm() {
        name = ""
        colorHex = "#0C66E4"
        customColor = ColorParser.color(hex: colorHex)
    }

    private func revealAndSelect(_ tag: TaskTag) {
        let resolution = TagCatalogSelectionPolicy.revealSavedTag(
            tag,
            currentQuery: query
        )
        query = resolution.query
        selectedTagID = resolution.selectedTagID
        catalogOperationError = nil
    }

    private func updateNameFieldFrame(_ frame: CGRect) {
        guard frame != nameFieldWindowFrame else { return }
        nameFieldWindowFrame = frame
    }

    @ViewBuilder
    private var tagKeyboardDismissInstaller: some View {
        #if os(iOS)
        TagKeyboardDismissInstaller(
            isEnabled: isNameFocused,
            protectedFrame: nameFieldWindowFrame
        ) {
            dismissTagKeyboard()
        }
        #else
        EmptyView()
        #endif
    }

    private func dismissTagKeyboard() {
        isNameFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

struct TagEditorFields: View {
    @Environment(\.ktPlatformContext) private var platform
    @Binding var name: String
    @Binding var colorHex: String
    @Binding var customColor: Color
    var isNameFocused: FocusState<Bool>.Binding
    var onNameFrameChange: (CGRect) -> Void
    var onSubmit: () -> Void

    @ViewBuilder
    var body: some View {
        if platform.isDesktop {
            VStack(alignment: .leading, spacing: 8) {
                Text("Name")
                    .font(.subheadline.weight(.medium))
                TextField("Name", text: $name, prompt: Text("Tag name"))
                    .labelsHidden()
                    .accessibilityLabel("Tag name")
                    .focused(isNameFocused)
                    .submitLabel(.done)
                    .onSubmit(onSubmit)
                    .ktDesktopInputSurface(isFocused: isNameFocused.wrappedValue)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Color")
                    .font(.subheadline.weight(.medium))
                ColorPalettePicker(colorHex: $colorHex)
            }

            TagColorPreviewRow(name: name, colorHex: colorHex)

            ColorPicker("Custom color", selection: $customColor, supportsOpacity: false)
                .frame(minHeight: 44)
                .onChange(of: customColor) { _, next in
                    colorHex = ColorParser.hex(from: next) ?? colorHex
                }
        } else {
            TextField("Name", text: $name)
                .focused(isNameFocused)
                .submitLabel(.done)
                .onSubmit(onSubmit)
                .background(nameFieldFrameReporter)
            ColorPalettePicker(colorHex: $colorHex)
            TagCurrentColorRow(colorHex: colorHex)
            ColorPicker("Custom color", selection: $customColor, supportsOpacity: false)
                .onChange(of: customColor) { _, next in
                    colorHex = ColorParser.hex(from: next) ?? colorHex
                }
        }
    }

    @ViewBuilder
    private var nameFieldFrameReporter: some View {
        #if os(iOS)
        TagNameFieldFrameReporter(onChange: onNameFrameChange)
        #else
        EmptyView()
        #endif
    }
}

private struct TagColorPreviewRow: View {
    var name: String
    var colorHex: String

    private var normalizedColorHex: String {
        ColorParser.normalizedHex(colorHex)
    }

    private var previewName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Tag preview" : trimmed
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Preview")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TagChip(
                    name: previewName,
                    color: ColorParser.color(hex: normalizedColorHex)
                )
            }
            Spacer(minLength: 12)
            Text(normalizedColorHex)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(previewName), color \(normalizedColorHex)")
    }
}

private struct TagCurrentColorRow: View {
    var colorHex: String

    private var normalizedColorHex: String {
        ColorParser.normalizedHex(colorHex)
    }

    var body: some View {
        HStack(spacing: 12) {
            Text("Current color")
            Spacer()
            Text(normalizedColorHex)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Circle()
                .fill(ColorParser.color(hex: normalizedColorHex))
                .frame(width: 24, height: 24)
                .overlay {
                    Circle()
                        .stroke(.separator.opacity(0.45), lineWidth: 1)
                }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Current color \(normalizedColorHex)")
    }
}

private struct TagEditSheet: View {
    @Environment(WorkspaceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.ktPlatformContext) private var platform
    let tag: TaskTag
    let onSave: (TaskTag) -> Void
    @State private var name: String
    @State private var colorHex: String
    @State private var customColor: Color
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var nameFieldWindowFrame = CGRect.null
    @FocusState private var isNameFocused: Bool

    init(tag: TaskTag, onSave: @escaping (TaskTag) -> Void) {
        self.tag = tag
        self.onSave = onSave
        _name = State(initialValue: tag.name)
        _colorHex = State(initialValue: ColorParser.normalizedHex(tag.colorHex))
        _customColor = State(initialValue: ColorParser.color(hex: tag.colorHex))
    }

    var body: some View {
        NavigationStack {
            editTagContent
            .navigationTitle("Edit Tag")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .background(tagKeyboardDismissInstaller)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismissTagKeyboard()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        dismissTagKeyboard()
                        save()
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("Save")
                        }
                    }
                    .disabled(isSaving || trimmedName.isEmpty)
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
                }
                #if os(iOS)
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismissTagKeyboard()
                    }
                }
                #endif
            }
            .onChange(of: colorHex) { _, next in
                customColor = ColorParser.color(hex: next)
            }
        }
        .ktAdaptiveSheetSizing(
            minimumWidth: 520,
            idealWidth: 600,
            maximumWidth: 700,
            minimumHeight: 400,
            idealHeight: 460,
            maximumHeight: 620
        )
    }

    @ViewBuilder
    private var editTagContent: some View {
        if platform.isDesktop {
            ScrollView {
                KTDesktopSectionSurface {
                    Text("Tag")
                        .font(.headline)
                    editorFields
                    if let errorMessage {
                        Divider()
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: 560)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(Color.ktGroupedBackground)
        } else {
            List {
                Section("Tag") {
                    editorFields
                }
            }
        }
    }

    private var editorFields: some View {
        TagEditorFields(
            name: $name,
            colorHex: $colorHex,
            customColor: $customColor,
            isNameFocused: $isNameFocused,
            onNameFrameChange: updateNameFieldFrame
        ) {
            if platform.isDesktop {
                save()
            } else {
                dismissTagKeyboard()
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateNameFieldFrame(_ frame: CGRect) {
        guard frame != nameFieldWindowFrame else { return }
        nameFieldWindowFrame = frame
    }

    @ViewBuilder
    private var tagKeyboardDismissInstaller: some View {
        #if os(iOS)
        TagKeyboardDismissInstaller(
            isEnabled: isNameFocused,
            protectedFrame: nameFieldWindowFrame
        ) {
            dismissTagKeyboard()
        }
        #else
        EmptyView()
        #endif
    }

    private func dismissTagKeyboard() {
        isNameFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func save() {
        guard !trimmedName.isEmpty, !isSaving else { return }
        isSaving = true
        errorMessage = nil
        var updated = tag
        updated.name = trimmedName
        updated.normalizedName = nil
        updated.colorHex = ColorParser.normalizedHex(colorHex)
        Task {
            let saved = await store.saveTag(updated)
            await MainActor.run {
                isSaving = false
                if let saved {
                    onSave(saved)
                    dismiss()
                } else {
                    errorMessage = store.errorMessage
                        ?? "The tag could not be saved. Try again."
                }
            }
        }
    }
}

struct ColorPalettePicker: View {
    @Environment(\.ktPlatformContext) private var platform
    @Binding var colorHex: String

    private struct PaletteColor {
        let name: String
        let hex: String
    }

    private let colors = [
        PaletteColor(name: "Blue", hex: "#0C66E4"),
        PaletteColor(name: "Green", hex: "#22C55E"),
        PaletteColor(name: "Amber", hex: "#F59E0B"),
        PaletteColor(name: "Red", hex: "#EF4444"),
        PaletteColor(name: "Purple", hex: "#A855F7"),
        PaletteColor(name: "Cyan", hex: "#06B6D4"),
        PaletteColor(name: "Pink", hex: "#EC4899"),
        PaletteColor(name: "Slate", hex: "#64748B")
    ]

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(colors, id: \.hex) { color in
                Button {
                    colorHex = color.hex
                } label: {
                    paletteSwatch(color)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(color.name) color")
                .accessibilityValue(isSelected(color) ? "Selected" : "Not selected")
            }
        }
    }

    @ViewBuilder
    private func paletteSwatch(_ color: PaletteColor) -> some View {
        let swatch = Circle()
            .fill(ColorParser.color(hex: color.hex))
            .frame(width: 30, height: 30)
            .overlay {
                if isSelected(color) {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                }
            }

        if platform.isDesktop {
            swatch
                .overlay {
                    if isSelected(color) {
                        Circle()
                            .stroke(Color.accentColor, lineWidth: 2)
                            .frame(width: 36, height: 36)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        } else {
            swatch
                .ktMinimumInteractionTarget()
        }
    }

    private func isSelected(_ color: PaletteColor) -> Bool {
        ColorParser.normalizedHex(colorHex) == ColorParser.normalizedHex(color.hex)
    }
}

#if os(iOS)
struct TagKeyboardDismissInstaller: UIViewRepresentable {
    var isEnabled: Bool
    var protectedFrame: CGRect
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.protectedFrame = protectedFrame
        context.coordinator.onTap = onTap
        uiView.installIfPossible()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class InstallerView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfPossible()
        }

        func installIfPossible() {
            guard let window, let coordinator else { return }
            coordinator.install(on: window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var protectedFrame = CGRect.null
        var onTap: () -> Void = {}

        private weak var installedWindow: UIWindow?
        private weak var recognizer: UITapGestureRecognizer?

        func install(on window: UIWindow) {
            guard installedWindow !== window else { return }
            uninstall()
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            installedWindow = window
            self.recognizer = recognizer
        }

        func uninstall() {
            if let recognizer, let installedWindow {
                installedWindow.removeGestureRecognizer(recognizer)
            }
            installedWindow = nil
            recognizer = nil
        }

        @objc private func handleTap() {
            guard isEnabled else { return }
            onTap()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled else { return false }
            guard let window = installedWindow else { return true }
            let location = touch.location(in: window)
            return protectedFrame.isNull || !protectedFrame.insetBy(dx: -8, dy: -8).contains(location)
        }
    }
}

private struct TagNameFieldFrameReporter: UIViewRepresentable {
    var onChange: (CGRect) -> Void

    func makeUIView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ReporterView, context: Context) {
        uiView.onChange = onChange
        uiView.reportFrame()
    }

    final class ReporterView: UIView {
        var onChange: (CGRect) -> Void = { _ in }
        private var lastReportedFrame = CGRect.null

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportFrame()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrame()
        }

        func reportFrame() {
            guard let window else {
                guard !lastReportedFrame.isNull else { return }
                lastReportedFrame = .null
                DispatchQueue.main.async { [onChange] in onChange(.null) }
                return
            }
            let frame = convert(bounds, to: window)
            guard frame != lastReportedFrame else { return }
            lastReportedFrame = frame
            DispatchQueue.main.async { [onChange] in onChange(frame) }
        }
    }
}
#endif

private struct TaskActivityEntryRow: View {
    var entry: TaskActivityEntry
    var isBusy: Bool
    var edit: () -> Void
    var delete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.authorDisplayName.isEmpty ? "Someone" : entry.authorDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                        if entry.updatedAt != nil {
                            Text("(edited)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Menu {
                    Button {
                        edit()
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        delete()
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel("Activity actions")
            }

            Text(entry.body)
                .font(.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
    }
}

#if os(iOS)
struct ActivityKeyboardDismissInstaller: UIViewRepresentable {
    var isEnabled: Bool
    var protectedFrame: CGRect
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.protectedFrame = protectedFrame
        context.coordinator.onTap = onTap
        uiView.installIfPossible()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class InstallerView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installIfPossible()
        }

        func installIfPossible() {
            guard let window, let coordinator else { return }
            coordinator.install(on: window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var protectedFrame = CGRect.null
        var onTap: () -> Void = {}

        private weak var installedWindow: UIWindow?
        private weak var recognizer: UITapGestureRecognizer?

        func install(on window: UIWindow) {
            guard installedWindow !== window else { return }
            uninstall()
            let tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tapRecognizer.cancelsTouchesInView = false
            tapRecognizer.delaysTouchesEnded = false
            tapRecognizer.delegate = self
            window.addGestureRecognizer(tapRecognizer)
            installedWindow = window
            recognizer = tapRecognizer
        }

        func uninstall() {
            if let recognizer, let installedWindow {
                installedWindow.removeGestureRecognizer(recognizer)
            }
            installedWindow = nil
            recognizer = nil
        }

        @objc private func handleTap() {
            guard isEnabled else { return }
            onTap()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Dismissing the composer must not prevent SwiftUI buttons from
            // handling the same tap (including Archive and Delete).
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled else { return false }
            guard let window = installedWindow else { return true }
            let location = touch.location(in: window)
            if !protectedFrame.isNull && protectedFrame.insetBy(dx: -8, dy: -8).contains(location) {
                return false
            }
            return true
        }
    }
}

private struct ActivityComposerFrameReporter: UIViewRepresentable {
    var onChange: (CGRect) -> Void

    func makeUIView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ReporterView, context: Context) {
        uiView.onChange = onChange
        uiView.reportFrame()
    }

    final class ReporterView: UIView {
        var onChange: (CGRect) -> Void = { _ in }
        private var lastReportedFrame = CGRect.null

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportFrame()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportFrame()
        }

        func reportFrame() {
            guard let window else {
                guard !lastReportedFrame.isNull else { return }
                lastReportedFrame = .null
                DispatchQueue.main.async { [onChange] in
                    onChange(.null)
                }
                return
            }
            let frame = convert(bounds, to: window)
            guard frame != lastReportedFrame else { return }
            lastReportedFrame = frame
            DispatchQueue.main.async { [onChange] in
                onChange(frame)
            }
        }
    }
}
#endif

extension Binding where Value == Date {
    init(_ source: Binding<Date?>, replacingNilWith fallback: Date) {
        self.init(
            get: { source.wrappedValue ?? fallback },
            set: { source.wrappedValue = $0 }
        )
    }
}
