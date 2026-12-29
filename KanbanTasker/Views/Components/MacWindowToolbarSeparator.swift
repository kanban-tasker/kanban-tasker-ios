#if os(macOS)
import AppKit
import SwiftUI

/// Apply a window-scoped native separator preference without changing toolbar
/// controls, materials or safe areas. This improves normal-window presentation;
/// the sidebar seam still appears in full screen (see the October 23 UI audit).
/// Setting this preference is not proof that every split-item separator is gone.
struct MacWindowToolbarSeparator: NSViewRepresentable {
    func makeNSView(context: Context) -> MacWindowToolbarSeparatorView {
        MacWindowToolbarSeparatorView()
    }

    func updateNSView(_ view: MacWindowToolbarSeparatorView, context: Context) {
        view.apply(to: view.window)
    }

    static func dismantleNSView(_ view: MacWindowToolbarSeparatorView, coordinator: ()) {
        view.restore()
    }
}

final class MacWindowToolbarSeparatorView: NSView {
    private weak var styledWindow: NSWindow?
    private var previousStyle: NSTitlebarSeparatorStyle?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply(to: window)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(to window: NSWindow?) {
        if styledWindow !== window {
            restore()
            styledWindow = window
            previousStyle = window?.titlebarSeparatorStyle
        }
        window?.titlebarSeparatorStyle = .none
    }

    func restore() {
        if let styledWindow, let previousStyle, styledWindow.titlebarSeparatorStyle == .none {
            styledWindow.titlebarSeparatorStyle = previousStyle
        }
        styledWindow = nil
        previousStyle = nil
    }
}
#endif
