import SwiftUI

struct ListReorderDirectionAvailability {
    let canMoveUp: Bool
    let canMoveDown: Bool

    init(isFirst: Bool, isLast: Bool, hasEarlier: Bool, hasMore: Bool) {
        // A retained window edge is not necessarily the whole list's edge.
        canMoveUp = !isFirst || hasEarlier
        canMoveDown = !isLast || hasMore
    }
}

/// The route carries its authority into SwiftUI's sheet content. A separate
/// Boolean and optional owner can produce a sheet from a stale View snapshot.
struct HostedListReorderPresentation: Identifiable {
    let id = UUID()
    let owner: UUID
    let selection: UUID
    let listID: Int

    @MainActor init?(viewport: HostedListsViewport) {
        guard viewport.owns(viewport.owner), let selected = viewport.selected else { return nil }
        owner = viewport.owner
        selection = viewport.selectionIdentity
        listID = selected.id
    }

    @MainActor func isCurrent(in viewport: HostedListsViewport) -> Bool {
        viewport.owns(owner) && viewport.selectionIdentity == selection && viewport.selected?.id == listID
    }
}

struct HostedListReorderSheet: View {
    @Environment(\.dismiss) private var dismiss
    let viewport: HostedListsViewport
    let presentation: HostedListReorderPresentation
    let onClose: () -> Void
    @State private var order = HostedListsViewport()
    @State private var hasAttemptedLoad = false

    private var isCurrent: Bool { presentation.isCurrent(in: viewport) }
    private var canRead: Bool {
        isCurrent && !order.isLoading && !order.isWriting && !order.hasLostAuthority
            && !order.requiresWriteReconciliation && (order.retryAt.map { $0 <= Date() } ?? true)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Moves apply to the complete active manual order, including completed items.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !isCurrent {
                        Text("This list changed. Close this sheet and reopen Reorder items.")
                            .foregroundStyle(.secondary)
                    } else {
                        if let window = order.windows[.manual] {
                            rows(window)
                            if window.items.isEmpty {
                                Text("No items to reorder.").foregroundStyle(.secondary)
                            }
                        }
                        if !hasAttemptedLoad || order.isLoading {
                            HStack { Spacer(); ProgressView("Loading items"); Spacer() }.padding(.vertical, 16)
                        } else if let error = order.errorMessage {
                            Text(error).foregroundStyle(.secondary)
                            if !order.hasLostAuthority && !order.requiresWriteReconciliation {
                                retryControl
                            }
                        } else if order.windows[.manual] == nil {
                            Text("Unable to load this list.").foregroundStyle(.secondary)
                            retryControl
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            .navigationTitle("Reorder List")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .ktAdaptiveSheetSizing(minimumWidth: 440, idealWidth: 560, maximumWidth: 720,
                               minimumHeight: 320, idealHeight: 520, maximumHeight: 800)
        #if os(macOS)
        .presentationSizing(.fitted)
        #endif
        .task(id: presentation.id) { await load() }
        .onChange(of: isCurrent) { _, current in if !current { order.close() } }
        .onDisappear { order.close(); onClose() }
    }

    private var retryControl: some View {
        // A throttled read must become retryable without requiring another
        // unrelated state change or closing/reopening the sheet.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = order.retryAt.map { max(0, Int(ceil($0.timeIntervalSince(context.date)))) } ?? 0
            Button(remaining > 0 ? "Try again in \(remaining)s" : "Try again") { Task { await load() } }
                .frame(minHeight: 44).disabled(!canRead || remaining > 0)
        }
    }

    private func rows(_ window: AgendaListItemWindow) -> some View {
        let owner = order.owner
        return LazyVStack(alignment: .leading, spacing: 8) {
            if window.hasEarlier {
                Button("Previous items") { Task { if isCurrent { await order.advance(.manual, forward: false, owner: owner, window: window) } } }
                    .frame(minHeight: 44).disabled(!canRead)
            }
            ForEach(window.items) { item in
                let directions = ListReorderDirectionAvailability(
                    isFirst: window.items.first?.id == item.id, isLast: window.items.last?.id == item.id,
                    hasEarlier: window.hasEarlier, hasMore: window.hasMore)
                HStack {
                    Text(item.title).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Move up", systemImage: "arrow.up") { move(item, direction: -1) }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        .accessibilityLabel("Move \(item.title) up")
                        .help("Move \(item.title) up")
                        .disabled(!directions.canMoveUp)
                    Button("Move down", systemImage: "arrow.down") { move(item, direction: 1) }
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                        .accessibilityLabel("Move \(item.title) down")
                        .help("Move \(item.title) down")
                        .disabled(!directions.canMoveDown)
                }
                .disabled(!isCurrent || order.isLoading || order.isWriting || order.hasLostAuthority || order.requiresWriteReconciliation)
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    guard isCurrent, order.owns(owner), order.windows[.manual] === window else { return }
                    order.setVisible(.manual, id: item.id, visible: visible)
                    if visible { Task { if isCurrent { await order.continueVisible(.manual, owner: owner, window: window) } } }
                }
                .onDisappear {
                    guard order.owns(owner), order.windows[.manual] === window else { return }
                    order.setVisible(.manual, id: item.id, visible: false)
                }
            }
            if window.hasMore {
                Button("More items") { Task { if isCurrent { await order.advance(.manual, forward: true, owner: owner, window: window) } } }
                    .frame(minHeight: 44).disabled(!canRead)
            }
        }
    }

    private func load() async {
        guard canRead, !Task.isCancelled else { return }
        hasAttemptedLoad = true
        if order.selected == nil {
            let parent = viewport, route = presentation
            await parent.configureReorder(order, isCurrent: { route.isCurrent(in: parent) })
        } else {
            // Resume a bounded pending refill instead of discarding it on Retry.
            await order.refreshItems(query: "", showCompleted: true, manual: true)
        }
    }

    private func move(_ item: TaskListItem, direction: Int) {
        let owner = order.owner
        Task {
            guard isCurrent, order.owns(owner), !order.isLoading else { return }
            if await order.move(item, direction: direction), isCurrent, order.owns(owner) {
                await order.refreshItems(query: "", showCompleted: true, manual: true)
            }
        }
    }
}
