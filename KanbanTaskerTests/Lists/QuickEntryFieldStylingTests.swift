import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class QuickEntryFieldStylingTests: XCTestCase {
    func testEntryFieldHasMinimumTouchHeight() {
        let view = TextField("Add to list", text: .constant(""))
            .textFieldStyle(QuickEntryFieldStyle())
        #if os(macOS)
        let host = NSHostingView(rootView: view.frame(width: 280))
        let size = host.fittingSize
        #else
        let size = UIHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: 280, height: 200))
        #endif
        XCTAssertGreaterThanOrEqual(size.height, 44)
    }

    func testInlineEntryRendersAtCompactAndWideWidths() async throws {
        for width in [CGFloat(320), 720] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let view = HStack {
                        TextField("Add to Release checklist", text: .constant(""))
                            .textFieldStyle(QuickEntryFieldStyle())
                        Button("Add", systemImage: "plus") {}
                            .frame(minWidth: 44, minHeight: 44).disabled(true)
                    }
                    .padding(20).frame(width: width, height: 160)
                    .background(Color.ktGroupedBackground)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, typeSize)
                    #if os(macOS)
                    let host = NSHostingView(rootView: view)
                    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 160),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.contentView = host
                    window.makeKeyAndOrderFront(nil)
                    defer { window.orderOut(nil); window.contentView = nil }
                    try await Task.sleep(for: .milliseconds(100))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let image = NSImage(size: host.bounds.size)
                    image.addRepresentation(bitmap)
                    #else
                    // ImageRenderer cannot render UIKit-backed text fields.
                    // Capture a real hosting window rather than its unsupported-view marker.
                    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let host = UIHostingController(rootView: view)
                    let window = UIWindow(windowScene: scene)
                    window.frame = CGRect(x: 0, y: 0, width: width, height: 160)
                    window.rootViewController = host
                    window.makeKeyAndVisible()
                    defer { window.isHidden = true; window.rootViewController = nil }
                    try await Task.sleep(for: .milliseconds(100))
                    host.view.layoutIfNeeded()
                    let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                        host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                    }
                    #endif
                    let shot = XCTAttachment(image: image)
                    shot.name = "Inline list entry \(width) \(scheme) \(typeSize)"
                    shot.lifetime = .keepAlways
                    add(shot)
                }
            }
        }
    }
}
