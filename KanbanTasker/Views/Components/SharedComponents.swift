import SwiftUI

enum KTDesign {
    static let screenPadding: CGFloat = 20
    static let scrollBottomPadding: CGFloat = 120
    static let cardRadius: CGFloat = 14
    static let panelRadius: CGFloat = 18
}

extension Color {
    static var ktGroupedBackground: Color {
        #if os(iOS)
        Color(.systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    static var ktSecondaryGroupedBackground: Color {
        #if os(iOS)
        Color(.secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}

extension View {
    @ViewBuilder
    func ktInlineNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktNoAutocapitalization() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktWordsAutocapitalization() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.words)
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktURLKeyboard() -> some View {
        #if os(iOS)
        self.keyboardType(.URL)
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktFloatingTabInset() -> some View {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            modifier(KTFloatingTabInset())
        } else {
            self.safeAreaPadding(.bottom, 92)
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func ktInteractiveKeyboardDismiss() -> some View {
        #if os(iOS)
        self.scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }
}

#if os(iOS)
@available(iOS 27.1, *)
private struct KTFloatingTabInset: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge

    func body(content: Content) -> some View {
        // Native side-mounted tabs already reserve their own horizontal safe area.
        // Keep the established bottom clearance only for bottom-mounted tabs.
        content.safeAreaPadding(.bottom, KTFloatingTabClearance.bottom(verticalEdge: toolbarVerticalEdge))
    }
}

enum KTFloatingTabClearance {
    static func bottom(verticalEdge: HorizontalEdge?) -> CGFloat {
        verticalEdge == nil ? 92 : 0
    }
}
#endif

struct ScreenHeader<Trailing: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var title: String
    var subtitle: String?
    var subtitleStyle: AnyShapeStyle = AnyShapeStyle(.secondary)
    @ViewBuilder var trailing: Trailing

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        layout {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(isCompact ? .title.weight(.bold) : .largeTitle.weight(.bold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.82)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(isCompact ? .footnote : .subheadline)
                        .foregroundStyle(subtitleStyle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !dynamicTypeSize.isAccessibilitySize {
                Spacer(minLength: 8)
            }
            trailing
        }
        .padding(.horizontal, KTDesign.screenPadding)
        .padding(.top, isCompact ? 6 : 10)
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = EmptyView()
    }
}

struct HeaderAddButton: View {
    let title: LocalizedStringKey
    var isDisabled = false
    var action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(action: action) {
            Label(title, systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .disabled(isDisabled)
        .help(Text(title))
        #else
        Button(action: action) {
            Image(systemName: "plus")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Color.accentColor, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isDisabled ? 0.45 : 1)
        .disabled(isDisabled)
        .accessibilityLabel(Text(title))
        #endif
    }
}

struct KoraShortcutButton: View {
    @Environment(KoraPresentationCoordinator.self) private var kora
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    var boardId: Int?

    init(boardId: Int? = nil) {
        self.boardId = boardId
    }

    var body: some View {
        if horizontalSizeClass == .compact {
            Button {
                kora.present(boardId: boardId)
            } label: {
                Image(systemName: "sparkles")
                    .font(.headline)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background(.regularMaterial, in: Circle())
            .accessibilityLabel("Ask Kora")
        }
    }
}

struct GlassToolbar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) {
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        }
    }
}

struct FilterControlDeck<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.22), lineWidth: 1)
        }
    }
}

struct FilterSummaryButton: View {
    var activeCount: Int
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                Text("Filters")
                if activeCount > 0 {
                    Text("\(activeCount)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.accentColor, in: Capsule())
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(Color.ktSecondaryGroupedBackground, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(activeCount > 0 ? Color.accentColor.opacity(0.32) : Color.secondary.opacity(0.24), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(activeCount == 0 ? "Filters" : "Filters, \(activeCount) active")
    }
}

/// Reserve the same target even when empty so typing cannot resize the search row.
struct ItemSearchClearButton: View {
    var isVisible: Bool
    var clear: () -> Void

    var body: some View {
        Button(action: clear) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
                .ktMinimumInteractionTarget()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isVisible ? 1 : 0)
        .disabled(!isVisible)
        .allowsHitTesting(isVisible)
        .accessibilityLabel("Clear item search")
        .accessibilityHidden(!isVisible)
    }
}

struct FilterChip: View {
    var title: String
    var systemImage: String?
    var onRemove: (() -> Void)?

    var body: some View {
        if let onRemove {
            Button(action: onRemove) {
                badge
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(title) filter")
            .accessibilityHint("Clears only this filter.")
            .help("Remove \(title) filter")
        } else {
            badge
        }
    }

    private var badge: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
            }
            Text(title)
                .lineLimit(1)
            if onRemove != nil {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .overlay {
            Capsule()
                .stroke(Color.accentColor.opacity(0.24), lineWidth: 1)
        }
    }
}

struct FilterSheetRow<Trailing: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var title: String
    var systemImage: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 12) }
            trailing
        }
    }
}

struct SectionPanel<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var title: String
    var subtitle: String?
    var subtitleStyle: AnyShapeStyle
    var accessory: AnyView?
    @ViewBuilder var content: Content

    init(title: String, subtitle: String? = nil, subtitleStyle: AnyShapeStyle = AnyShapeStyle(.secondary), accessory: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleStyle = subtitleStyle
        self.accessory = accessory
        self.content = content()
    }

    var body: some View {
        let headingLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
        VStack(alignment: .leading, spacing: 14) {
            headingLayout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(subtitleStyle)
                    }
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                accessory
            }
            content
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.panelRadius, style: .continuous)
                .stroke(.separator.opacity(0.28), lineWidth: 1)
        }
    }
}

struct EmptyStateView: View {
    var icon: String
    var title: String
    var message: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(message)
        }
    }
}

struct MetricPill: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var title: String
    var value: Int
    var systemImage: String
    var tint: Color = .accentColor

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.headline)
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(value.formatted())
                    .font(.headline.weight(.bold))
                    .monospacedDigit()
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(minHeight: 64)
        .background(.background, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(.separator.opacity(0.25), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value.formatted())
    }
}

struct PriorityBadge: View {
    var priority: Priority

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(priority.color)
                .frame(width: 7, height: 7)
            Text(priority.rawValue)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(priority.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(priority.color.opacity(0.12), in: Capsule())
    }
}

struct TagChip: View {
    var name: String
    var color: Color?
    var isCompact = false

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color ?? .clear)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(name)
                .foregroundStyle(Color.primary)
        }
        .font(isCompact ? .caption2.weight(.semibold) : .caption.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, isCompact ? 7 : 8)
        .padding(.vertical, isCompact ? 3 : 4)
        .background((color ?? .clear).opacity(0.14), in: Capsule())
        .animation(nil, value: color)
        .accessibilityElement(children: .combine)
    }
}

struct BoardBadge: View {
    var name: String
    var color: Color = .accentColor

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 4)
                .fill(color)
                .frame(width: 12, height: 12)
            Text(name)
                .lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }
}

struct TaskCardView: View {
    @Environment(WorkspaceStore.self) private var store
    var task: KanbanTask
    var boardName: String?
    var tagCatalog: [TaskTag]
    var showsColumn: Bool = true
    // nil preserves legacy callers; boards explicitly choose Compact or Detailed.
    var detailed: Bool? = nil
    var checklistVisibility: Bool? = nil
    var onMoveToColumn: (() -> Void)? = nil
    var onOpen: () -> Void
    var onToggleStep: (TaskStep) -> Void = { _ in }
    @State private var isChecklistExpanded = false

    private var previewSummary: (total: Int, completed: Int)? {
        detailed == nil ? nil : store.checklistPreviewSummary(for: task)
    }

    private var completedSteps: Int {
        previewSummary?.completed ?? task.effectiveCompletedChecklistCount
    }

    private var stepCount: Int {
        previewSummary?.total ?? task.effectiveChecklistCount
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(task.title.isEmpty ? "Untitled task" : task.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)

                    if let description = task.description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 4)
                if let onMoveToColumn {
                    Button(action: onMoveToColumn) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.subheadline)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Move to Column")
                    .accessibilityHint("Choose a destination for this task.")
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.leading, 15)
            .overlay(alignment: .leading) {
                // Decoration follows the header's intrinsic height; it must
                // not expand the header when a native drag host measures it.
                RoundedRectangle(cornerRadius: 3)
                    .fill(task.effectivePriority.color)
                    .frame(width: 5)
            }

            if detailed == true, stepCount > 0 {
                AgendaInlineChecklist(task: task, onOpen: onOpen, externalVisibility: checklistVisibility)
                    .padding(.top, 5)
            }

            if !task.tagList.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(task.tagList.prefix(4), id: \.self) { tag in
                        TagChip(name: tag, color: tagColor(tag))
                    }
                }
                .modifier(VisibleTagMetadataRegistration(workspaceID: task.workspaceId, names: Array(task.tagList.prefix(4)), hasInlineMetadata: task.tagDisplay != nil))
            }

            if boardName != nil || showsColumn || task.dueAt != nil || stepCount > 0 {
                HStack(spacing: 10) {
                    if let boardName {
                        BoardBadge(name: boardName)
                    }
                    if showsColumn {
                        Label(task.category, systemImage: "rectangle.split.3x1")
                            .lineLimit(1)
                    }
                    if let dueText = TaskDateGrouping.dueText(task) {
                        Label(dueText, systemImage: "calendar")
                            .foregroundStyle(TaskDateGrouping.isOverdue(task) ? .red : .secondary)
                            .accessibilityLabel(TaskDateGrouping.accessibleDueText(task))
                    }
                    if stepCount > 0 {
                        Label("\(completedSteps)/\(stepCount)", systemImage: "checklist")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            if detailed == nil, let steps = task.steps, !steps.isEmpty {
                ChecklistStepPreview(
                    steps: steps,
                    limit: 3,
                    isExpanded: $isChecklistExpanded,
                    onToggle: onToggleStep
                )
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous)
                .stroke(.separator.opacity(0.35), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: KTDesign.cardRadius, style: .continuous))
        .onTapGesture(perform: onOpen)
    }

    private func tagColor(_ name: String) -> Color? {
        if let display = task.tagDisplay {
            return ColorParser.resolvedColor(hex: display.first { Data($0.rawName.utf8) == Data(name.utf8) }?.colorHex)
        }
        if store.usesBoundedDiscoveryCatalogs {
            return ColorParser.resolvedColor(hex: store.visibleTagMetadata.metadata(workspace: task.workspaceId ?? store.selectedWorkspaceId, rawName: name)?.colorHex)
        }
        let tag = tagCatalog.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return ColorParser.resolvedColor(hex: tag?.colorHex)
    }
}

enum TaskPresentationStyle {
    case card
    case compact
}

struct CompactTaskRowView: View {
    @Environment(WorkspaceStore.self) private var store
    var task: KanbanTask
    var boardName: String?
    var tagCatalog: [TaskTag]
    var showsWorkspaceContext = false
    var showsColumn: Bool = true
    var detailed = false
    var showsEmbeddedChecklist = true
    var onOpen: () -> Void
    var onToggleStep: (TaskStep) -> Void = { _ in }
    @State private var isChecklistExpanded = false
    @State private var expandedTags = false

    private var visibleTags: [String] {
        Array(task.tagList.prefix(detailed && expandedTags ? 30 : 3))
    }

    private var previewSummary: (total: Int, completed: Int)? {
        showsEmbeddedChecklist ? nil : store.checklistPreviewSummary(for: task)
    }

    private var completedSteps: Int {
        previewSummary?.completed ?? task.effectiveCompletedChecklistCount
    }

    private var stepCount: Int {
        previewSummary?.total ?? task.effectiveChecklistCount
    }

    private var displayBoardName: String? {
        task.boardName ?? boardName
    }

    private var displayColumnName: String {
        task.columnName ?? task.category
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 3)
                .fill(task.effectivePriority.color)
                .frame(width: 5)

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(task.title.isEmpty ? "Untitled task" : task.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(detailed ? nil : 2)
                    Spacer(minLength: 4)
                    if task.effectivePriority != .none {
                        PriorityDot(priority: task.effectivePriority)
                    }
                }

                if let workspaceName = TaskWorkspaceContextPolicy.displayName(
                    task.workspaceName,
                    showsWorkspaceContext: showsWorkspaceContext
                ) {
                    Label(workspaceName, systemImage: "building.2")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                }

                HStack(spacing: 8) {
                    if let displayBoardName {
                        Label(displayBoardName, systemImage: "square.fill")
                            .lineLimit(1)
                    }
                    if showsColumn {
                        Label(displayColumnName, systemImage: "rectangle.split.3x1")
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if let dueText = TaskDateGrouping.dueText(task) {
                        Label(dueText, systemImage: "calendar")
                            .foregroundStyle(TaskDateGrouping.isOverdue(task) ? .red : .secondary)
                            .accessibilityLabel(TaskDateGrouping.accessibleDueText(task))
                            .lineLimit(1)
                    }
                    if stepCount > 0 && !detailed {
                        Label("\(completedSteps)/\(stepCount)", systemImage: "checklist")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)

                if detailed, let description = task.description,
                   !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }

                if detailed, stepCount > 0 {
                    AgendaInlineChecklist(task: task, onOpen: onOpen)
                        .padding(.top, 5)
                } else if !detailed, showsEmbeddedChecklist, let steps = task.steps, !steps.isEmpty {
                    ChecklistStepPreview(
                        steps: steps,
                        limit: 2,
                        isExpanded: $isChecklistExpanded,
                        onToggle: onToggleStep
                    )
                }

                if !task.tagList.isEmpty {
                    FlowLayout(spacing: 5, constrainToWidth: detailed) {
                        ForEach(visibleTags, id: \.self) { tag in
                            TagChip(name: tag, color: tagColor(tag), isCompact: true)
                        }

                        if detailed, task.tagList.count > 3 {
                            Button {
                                expandedTags.toggle()
                            } label: {
                                Text(expandedTags ? "Fewer tags" : AgendaDetailCopy.moreTags(min(30, task.tagList.count) - 3))
                                    .font(.caption.weight(.semibold))
                                    .frame(minWidth: 44, minHeight: AgendaDetailMetrics.rowHeight)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)

                            if expandedTags, task.tagList.count > 30 {
                                Button(action: onOpen) {
                                    Text("Open all \(task.tagList.count) tags")
                                        .font(.caption.weight(.semibold))
                                        .frame(minHeight: AgendaDetailMetrics.rowHeight)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.tint)
                            }
                        }
                    }
                    .modifier(VisibleTagMetadataRegistration(
                        workspaceID: task.workspaceId,
                        names: visibleTags,
                        hasInlineMetadata: task.tagDisplay != nil
                    ))
                }
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 3)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.ktSecondaryGroupedBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(.separator.opacity(0.28), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onOpen)
    }

    private func tagColor(_ name: String) -> Color? {
        if let display = task.tagDisplay {
            return ColorParser.resolvedColor(hex: display.first { Data($0.rawName.utf8) == Data(name.utf8) }?.colorHex)
        }
        if store.usesBoundedDiscoveryCatalogs {
            let workspace = task.workspaceId ?? store.selectedWorkspaceId
            let metadata = store.visibleTagMetadata.metadata(workspace: workspace, rawName: name)
            return ColorParser.resolvedColor(hex: metadata?.colorHex)
        }
        let tag = tagCatalog.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return ColorParser.resolvedColor(hex: tag?.colorHex)
    }
}

/// Scroll visibility, not lazy onAppear prefetch, admits shared color requests.
struct VisibleTagMetadataRegistration: ViewModifier {
    @Environment(WorkspaceStore.self) private var store
    let workspaceID: Int?
    let names: [String]
    var hasInlineMetadata = false
    @State private var registration = UUID()
    @State private var visible = false

    private var inputIdentity: String {
        "\(store.hostedTagOwnerIdentity ?? "local"):\(workspaceID ?? store.selectedWorkspaceId):\(store.tagMetadataRevision):\(hasInlineMetadata):\(EditorTagDraftNames.serialize(names))"
    }

    func body(content: Content) -> some View {
        content
            .onScrollVisibilityChange(threshold: 0.01) { isVisible in
                visible = isVisible; updateRegistration()
            }
            .task(id: Data(inputIdentity.utf8)) { updateRegistration() }
            .onDisappear { visible = false; store.visibleTagMetadata.unregister(registration) }
    }

    private func updateRegistration() {
        guard visible, !hasInlineMetadata, store.usesBoundedDiscoveryCatalogs else {
            store.visibleTagMetadata.unregister(registration); return
        }
        store.configureVisibleTagMetadata()
        store.visibleTagMetadata.register(registration, workspace: workspaceID ?? store.selectedWorkspaceId, names: names)
    }
}

struct ChecklistStepPreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var steps: [TaskStep]
    var limit: Int
    @Binding var isExpanded: Bool
    var onToggle: (TaskStep) -> Void

    private var orderedSteps: [TaskStep] {
        steps.sorted { left, right in
            if left.position == right.position {
                return left.id < right.id
            }
            return left.position < right.position
        }
    }

    private var visibleSteps: [TaskStep] {
        guard !isExpanded else { return orderedSteps }
        return Array(orderedSteps.prefix(limit))
    }

    private var hiddenCount: Int {
        max(orderedSteps.count - visibleSteps.count, 0)
    }

    var body: some View {
        // The 44-point button already separates adjacent checkmarks.
        VStack(alignment: .leading, spacing: 0) {
            ForEach(visibleSteps) { step in
                HStack(spacing: 0) {
                    Button {
                        onToggle(step)
                    } label: {
                        Image(systemName: step.isComplete ? "checkmark.circle.fill" : "circle")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(step.isComplete ? .green : .secondary)
                            .ktMinimumInteractionTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(step.isComplete ? "Mark checklist item incomplete" : "Mark checklist item complete")
                    .accessibilityValue(step.title.isEmpty ? "Checklist item" : step.title)
                    .help(step.isComplete ? "Mark checklist item incomplete" : "Mark checklist item complete")

                    Text(step.title.isEmpty ? "Checklist item" : step.title)
                        .font(.subheadline)
                        .foregroundStyle(step.isComplete ? .secondary : .primary)
                        .strikethrough(step.isComplete, color: .secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)
                }
            }

            if hiddenCount > 0 || (isExpanded && orderedSteps.count > limit) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy) {
                        isExpanded.toggle()
                    }
                } label: {
                    Text(isExpanded ? "Show fewer checklist items" : "+\(hiddenCount) more")
                        .font(.caption.weight(.semibold))
                        .ktMinimumInteractionTarget()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
                .padding(.leading, 44)
            }
        }
    }
}

private struct TaskRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct PriorityDot: View {
    var priority: Priority

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(priority.color)
                .frame(width: 6, height: 6)
            Text(priority.rawValue)
        }
        .font(.caption2.weight(.bold))
        .foregroundStyle(priority.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(priority.color.opacity(0.12), in: Capsule())
    }
}

struct TaskListSection: View {
    enum Chrome {
        case plain
        case column
    }

    var title: String
    var emptyMessage: String
    var tasks: [KanbanTask]
    var store: WorkspaceStore
    var style: TaskPresentationStyle = .card
    var detailed = false
    var showsEmbeddedChecklist = true
    var showsWorkspaceContext = false
    var displayLimit: Int?
    var accessory: AnyView?
    var chrome: Chrome = .plain
    var totalCount: Int? = nil
    var onMoveTask: ((KanbanTask) -> Void)? = nil
    var isLoading = false
    var onMutationCompleted: (() -> Void)? = nil
    var tracksScrollTargets = false
    var layoutItems: [BoardTaskLayoutIdentity]? = nil
    var retainedTaskIDs: Set<Int> = []
    var expansion: Binding<Bool>? = nil
    var onAcknowledgedRemoval: ((KanbanTask) -> Void)? = nil
    var canStartMutation: (() -> Bool)? = nil
    var reloadWorkspaceAfterMutation = true
    var usesScrollTargets = false
    var scrollTargetNamespace: String? = nil
    @State private var isExpanded = false
    @State private var measuredRowHeights: [Int: CGFloat] = [:]
    @State private var pendingDestructiveAction: PendingTaskAction?

    private var expanded: Bool {
        get { expansion?.wrappedValue ?? isExpanded }
        nonmutating set {
            if let expansion { expansion.wrappedValue = newValue }
            else { isExpanded = newValue }
        }
    }

    var body: some View {
        sectionContent(store.remainingTaskRows(tasks))
            .modifier(TaskListSectionChromeModifier(chrome: chrome))
            .onChange(of: layoutItems?.map(\.id)) { _, ids in
                if let ids {
                    let retained = Set(ids)
                    measuredRowHeights = measuredRowHeights.filter { retained.contains($0.key) }
                }
            }
            .confirmationDialog(
                pendingDestructiveAction?.title ?? "Confirm task action",
                isPresented: Binding(
                    get: { pendingDestructiveAction != nil },
                    set: { if !$0 { pendingDestructiveAction = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pendingDestructiveAction {
                    Button(pendingDestructiveAction.buttonTitle, role: .destructive) {
                        let action = pendingDestructiveAction
                        self.pendingDestructiveAction = nil
                        Task {
                            guard canStartMutation?() ?? true else { return }
                            let removed: KanbanTask
                            let accepted: Bool
                            switch action {
                            case .archive(let task):
                                removed = task
                                accepted = await store.archiveTask(task, reloadWorkspace: reloadWorkspaceAfterMutation)
                            case .delete(let task):
                                removed = task
                                accepted = await store.deleteTask(task, reloadWorkspace: reloadWorkspaceAfterMutation)
                            }
                            if accepted { onAcknowledgedRemoval?(removed) }
                            onMutationCompleted?()
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingDestructiveAction = nil
                }
            } message: {
                Text(pendingDestructiveAction?.message ?? "")
            }
    }

    private func sectionContent(_ remaining: [KanbanTask]) -> some View {
        let count = max(0, (totalCount ?? tasks.count) - (tasks.count - remaining.count))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                    Text(CountLabelText.tasks(count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                accessory
            }

            if remaining.isEmpty {
                Text(isLoading ? "Loading tasks" : emptyMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            } else {
                LazyVStack(spacing: style == .compact ? 8 : 10) {
                    taskRows(remaining, count: count)
                }
                .scrollTargetLayout(isEnabled: tracksScrollTargets || usesScrollTargets)
            }
        }
    }

    private func taskRows(_ tasks: [KanbanTask], count: Int) -> some View {
        let visibleTasks = !expanded ? Array(tasks.prefix(displayLimit ?? tasks.count)) : tasks
        let tasksByID = Dictionary(uniqueKeysWithValues: visibleTasks.map { ($0.id, $0) })
        let identities = tracksScrollTargets && expanded
            ? BoardTaskLayoutIdentity.displayedIDs(layoutIDs: layoutItems?.map(\.id).filter { !store.taskWasDeleted($0, workspaceID: store.selectedWorkspaceId) } ?? [],
                retainedIDs: retainedTaskIDs, displayedIDs: visibleTasks.map(\.id))
            : visibleTasks.map(\.id)
        let estimatedHeight = measuredRowHeights.isEmpty ? 44
            : measuredRowHeights.values.reduce(0, +) / CGFloat(measuredRowHeights.count)
        return Group {
            ForEach(identities, id: \.self) { taskID in
                ZStack(alignment: .leading) {
                    if let task = tasksByID[taskID] {
                        taskRowWithActions(task)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if tracksScrollTargets, height > 0 { measuredRowHeights[taskID] = height }
                            }
                    } else {
                        // Evict full task data, not its logical position. Lightweight
                        // slots keep measured geometry until an anchored read returns.
                        Color.clear
                            .frame(height: measuredRowHeights[taskID] ?? estimatedHeight)
                            .accessibilityHidden(true)
                    }
                }
                .id(taskID)
                .modifier(AgendaScrollTargetIdentity(namespace: scrollTargetNamespace, itemID: taskID))
            }
            if let displayLimit, tasks.count > displayLimit {
                Button {
                    withAnimation(.snappy) { expanded.toggle() }
                } label: {
                    Text(expanded ? "Show less" : count > tasks.count ? "Show more" : "Show all \(tasks.count)")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func taskRowWithActions(_ task: KanbanTask) -> some View {
        taskRow(task)
            .taskContextMenuPreviewShape(cornerRadius: taskContextMenuCornerRadius)
            .contextMenu {
                if isCurrentWorkspaceTask(task) {
                    if let onMoveTask {
                        Button("Move", systemImage: "arrow.right.circle") { onMoveTask(task) }
                    } else {
                        Menu("Move") {
                            ForEach(store.columns(for: task.boardId)) { column in
                                Button(column.columnName) {
                                    Task { await store.moveTask(task, to: column) }
                                }
                            }
                        }
                    }
                    Button("Archive", systemImage: "archivebox") {
                        pendingDestructiveAction = .archive(task)
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        pendingDestructiveAction = .delete(task)
                    }
                } else {
                    Button("Open in Workspace", systemImage: "building.2") {
                        Task { await store.openTask(task) }
                    }
                }
            }
    }

    @ViewBuilder
    private func taskRow(_ task: KanbanTask) -> some View {
        switch style {
        case .card:
            TaskCardView(
                task: task,
                boardName: task.boardName ?? store.boardName(for: task.boardId),
                tagCatalog: store.tagCatalog,
                onOpen: {
                    Task { await store.openTask(task) }
                },
                onToggleStep: { step in
                    Task { await store.toggleChecklistStep(step, for: task) }
                }
            )
        case .compact:
            CompactTaskRowView(
                task: task,
                boardName: task.boardName ?? store.boardName(for: task.boardId),
                tagCatalog: store.tagCatalog,
                showsWorkspaceContext: showsWorkspaceContext,
                detailed: detailed,
                showsEmbeddedChecklist: showsEmbeddedChecklist,
                onOpen: {
                    Task { await store.openTask(task) }
                },
                onToggleStep: { step in
                    Task { await store.toggleChecklistStep(step, for: task) }
                }
            )
        }
    }

    private var taskContextMenuCornerRadius: CGFloat {
        switch style {
        case .card:
            return KTDesign.cardRadius
        case .compact:
            return 12
        }
    }

    private func isCurrentWorkspaceTask(_ task: KanbanTask) -> Bool {
        (task.workspaceId ?? store.selectedWorkspaceId) == store.selectedWorkspaceId
    }
}

struct AgendaScrollTargetIdentity: ViewModifier {
    var namespace: String?
    var itemID: Int
    var targetID: String? { namespace.map { "\($0):\(itemID)" } }

    @ViewBuilder
    func body(content: Content) -> some View {
        if let targetID { content.id(targetID) }
        else { content }
    }
}

private extension View {
    @ViewBuilder
    func taskContextMenuPreviewShape(cornerRadius: CGFloat) -> some View {
#if os(iOS)
        contentShape(
            .contextMenuPreview,
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
#else
        self
#endif
    }
}

private struct TaskListSectionChromeModifier: ViewModifier {
    var chrome: TaskListSection.Chrome

    func body(content: Content) -> some View {
        switch chrome {
        case .plain:
            content
                .padding(.vertical, 4)
        case .column:
            content
                .padding(.top, 18)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(.separator.opacity(0.22))
                        .frame(height: 1)
                        .padding(.trailing, 2)
                }
        }
    }
}

struct AgendaScopePill: View {
    var isAllWorkspaces: Bool

    var body: some View {
        if isAllWorkspaces {
            Label("All workspaces", systemImage: "building.2")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.blue.opacity(0.12), in: Capsule())
                .accessibilityLabel("Showing agenda across all workspaces")
        }
    }
}

struct AgendaWarningView: View {
    var message: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.24), lineWidth: 1)
        }
    }
}

private enum PendingTaskAction {
    case archive(KanbanTask)
    case delete(KanbanTask)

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

    var message: String {
        switch self {
        case .archive(let task):
            return "\"\(task.title.isEmpty ? "Untitled task" : task.title)\" will be hidden from active task views."
        case .delete(let task):
            return "\"\(task.title.isEmpty ? "Untitled task" : task.title)\" will be permanently deleted. This cannot be undone."
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat? = nil
    var constrainToWidth = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(constrainToWidth ? ProposedViewSize(width: width, height: nil) : .unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + (rowSpacing ?? spacing)
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(constrainToWidth ? ProposedViewSize(width: bounds.width, height: nil) : .unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + (rowSpacing ?? spacing)
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

extension WorkspaceStore {
    func boardName(for boardId: Int) -> String {
        discoveredBoardMetadata(id: boardId)?.name ?? "Unknown board"
    }

    func columns(for boardId: Int) -> [KanbanColumn] {
        columnsByBoard[boardId] ?? []
    }

    func activeTasks(for boardId: Int? = nil) -> [KanbanTask] {
        tasks
            .filter(\.isActive)
            .filter { boardId == nil || $0.boardId == boardId }
    }

    func taskCount(boardId: Int, includeArchived: Bool = false) -> Int {
        tasks.filter { $0.boardId == boardId && (includeArchived || $0.isActive) }.count
    }
}
