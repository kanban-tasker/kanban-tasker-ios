#if os(macOS)
import SwiftUI
import AppKit

/// Use the active window's existing sidebar binding and page search field.
/// Sheet editors and recovery screens must never route commands to the page behind them.
struct WorkspaceCommandContext {
    let pages: [AppPage]
    let navigation: Binding<AppSplitNavigationState>
    let navigate: (AppPage) -> Void
    let newTask: (() -> Void)?

    // A departing detail can still publish its focused values during a split-view
    // transition. Resolve against the live sidebar route, not that outgoing view.
    func taskAction(for command: PageTaskCommand?) -> (() -> Void)? {
        guard let newTask else { return nil }
        let route = navigation.wrappedValue
        guard route.page == .calendar || route.page == .scheduler ||
                (route.page == .boards && route.selectedBoardID != nil) else { return newTask }
        guard let command, command.route == route, command.enabled else { return nil }
        return command.action
    }
}

struct PageTaskCommand {
    let route: AppSplitNavigationState
    let enabled: Bool
    let action: () -> Void
}

struct PageSearchCommand {
    let route: AppSplitNavigationState
    let focus: FocusState<Bool>.Binding
}

extension FocusedValues {
    @Entry var pageTaskCommand: PageTaskCommand?
    @Entry var workspaceCommands: WorkspaceCommandContext?
    @Entry var focusWorkspaceSearch: PageSearchCommand?
}

struct MacWorkspaceCommands: Commands {
    @FocusedValue(\.workspaceCommands) private var context
    @FocusedValue(\.pageTaskCommand) private var pageTask
    @FocusedValue(\.focusWorkspaceSearch) private var search

    // Check native modality at invocation only. AppKit can still have the
    // departing sheet attached when SwiftUI rebuilds the menu after dismissal.
    private var activeContext: WorkspaceCommandContext? {
        guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
              NSApp.modalWindow == nil else { return nil }
        return context
    }

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Task") {
                activeContext?.taskAction(for: pageTask)?()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(context?.taskAction(for: pageTask) == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button("Find on Page") {
                guard let search, activeContext?.navigation.wrappedValue == search.route else { return }
                search.focus.wrappedValue = true
            }
            .keyboardShortcut("f")
            .disabled(search == nil || context?.navigation.wrappedValue != search?.route)
        }
        CommandMenu("Go") {
            ForEach(Array(AppPage.primaryPages.prefix(8).enumerated()), id: \.element.id) { index, page in
                Button(page.rawValue) { activeContext?.navigate(page) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    .disabled(context?.pages.contains(page) != true)
            }
            Divider()
            Button("Settings") { activeContext?.navigate(.settings) }
                .keyboardShortcut(",")
                .disabled(context == nil)
        }
    }
}
#endif
