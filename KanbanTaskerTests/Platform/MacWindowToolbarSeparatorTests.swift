#if os(macOS)
import AppKit
import XCTest
@testable import KanbanTasker

@MainActor
final class MacWindowToolbarSeparatorTests: XCTestCase {
    func testWindowPolicySetsSeparatorPreferenceWithoutChangingWindowLayout() {
        // Verifies the public window preference and layout invariants, not the
        // full-screen composite appearance; that live visual issue remains open.
        let window = makeWindow()
        let other = makeWindow()
        let toolbar = NSToolbar(identifier: "Header regression")
        window.toolbar = toolbar
        let frame = window.frame
        let layout = window.contentLayoutRect
        let mask = window.styleMask
        let view = MacWindowToolbarSeparatorView()

        window.contentView?.addSubview(view)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        XCTAssertEqual(other.titlebarSeparatorStyle, .automatic)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(window.contentLayoutRect, layout)
        XCTAssertEqual(window.styleMask, mask)
        XCTAssertTrue(window.toolbar === toolbar)
        XCTAssertNil(view.hitTest(.zero))

        view.apply(to: window)
        view.removeFromSuperview()
        XCTAssertEqual(window.titlebarSeparatorStyle, .automatic,
            "Repeated SwiftUI updates must not overwrite the original style")
    }

    func testMovingHostRestoresOldWindowAndStylesOnlyNewWindow() {
        let first = makeWindow()
        let second = makeWindow()
        first.titlebarSeparatorStyle = .line
        second.titlebarSeparatorStyle = .shadow
        let view = MacWindowToolbarSeparatorView()
        first.contentView?.addSubview(view)
        second.contentView?.addSubview(view)
        XCTAssertEqual(first.titlebarSeparatorStyle, .line)
        XCTAssertEqual(second.titlebarSeparatorStyle, .none)
        view.restore()
        XCTAssertEqual(second.titlebarSeparatorStyle, .shadow)
        view.restore()
        XCTAssertEqual(second.titlebarSeparatorStyle, .shadow)
    }

    func testDismantlingDoesNotOverwriteANewerWindowPreference() {
        let window = makeWindow()
        let view = MacWindowToolbarSeparatorView()
        window.contentView?.addSubview(view)
        window.titlebarSeparatorStyle = .line
        MacWindowToolbarSeparator.dismantleNSView(view, coordinator: ())
        XCTAssertEqual(window.titlebarSeparatorStyle, .line)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
}
#endif
