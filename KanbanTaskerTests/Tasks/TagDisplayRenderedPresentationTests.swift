import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TagDisplayRenderedPresentationTests: XCTestCase {
    func testInlineTaskAndListChipsRenderWithoutRegisteringDisplayLookups() async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://inline-tag-render.example.test")!
        let store = WorkspaceStore(configuration: configuration)
        store.authService = TagPresentationFixtureAuth()
        store.isSignedIn = true; store.selectedWorkspaceId = 7
        XCTAssertTrue(store.usesBoundedDiscoveryCatalogs)
        XCTAssertNotNil(store.hostedTagOwnerIdentity)
        store.configureVisibleTagMetadata()
        var task = KanbanTask.blank(boardId: 2, columnName: "Open")
        task.id = 1; task.workspaceId = 7; task.title = "Render-ready task"; task.tags = "Exact,Unknown"
        task.tagDisplay = [
            TagDisplay(workspaceId: 7, rawName: "Exact", tagId: 3, name: "Exact", colorHex: "#8000FF"),
            TagDisplay(workspaceId: 7, rawName: "Unknown", tagId: nil, name: "Unknown", colorHex: nil)
        ]
        var item = TaskListItem.blank(listId: 2)
        item.id = 2; item.workspaceId = 7; item.title = "Render-ready list item"
        item.tags = task.tags; item.tagDisplay = task.tagDisplay
        for scheme in [ColorScheme.light, .dark] {
            let content = VStack(alignment: .leading, spacing: 16) {
                TaskCardView(task: task, tagCatalog: [], onOpen: {})
                CompactTaskRowView(task: task, tagCatalog: [], onOpen: {})
                ListItemRow(item: item, tagCatalog: [], onToggle: {}, onEdit: {}, onArchive: {}, onConvert: {})
            }
            .padding(20).frame(width: 380, height: 600, alignment: .top)
            .background(Color.ktGroupedBackground).environment(store)
            .environment(\.colorScheme, scheme).preferredColorScheme(scheme).ignoresSafeArea()
            #if os(macOS)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 380, height: 600),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.close(); window.contentView = nil }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let host = UIHostingController(rootView: content)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 380, height: 600)
            window.rootViewController = host; window.makeKeyAndVisible(); host.view.frame = window.bounds
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(store.visibleTagMetadata.registrationCount, 0,
                "Ordinary render-ready task/list rows must not admit a separate metadata lookup")
            XCTAssertEqual(store.visibleTagMetadata.retainedMetadataCount, 0)
            #if os(macOS)
            host.layoutSubtreeIfNeeded()
            let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: representation)
            let image = NSImage(size: host.bounds.size); image.addRepresentation(representation)
            #else
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            #endif
            let capture = XCTAttachment(image: image)
            capture.name = "Inline tags first native layout \(scheme) purple Exact and neutral Unknown"
            capture.lifetime = .keepAlways; add(capture)
        }
        store.visibleTagMetadata.close()
    }
}
