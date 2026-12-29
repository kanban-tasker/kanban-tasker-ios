import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class WhatsNewPresentationTests: XCTestCase {
    func testLongReleaseNotesCanScrollToTheEnd() async throws {
        let release = WhatsNewRelease(
            id: "scroll-regression", version: "1.1.0", showAutomatically: false,
            highlights: (0..<20).map {
                .init(id: "item-\($0)", symbol: "calendar", title: "Update \($0)",
                      message: "Release notes remain readable and reachable in a short window, including with larger text.")
            }
        )
        let content = WhatsNewView(release: release, onDone: {})
            .environment(\.dynamicTypeSize, .accessibility3)
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 420),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = SnapshotHostingController(rootView: content)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        try await Task.sleep(for: .milliseconds(200))
        #if os(macOS)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NSScrollView }
            .first { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height })
        let document = try XCTUnwrap(scroll.documentView)
        let end = document.bounds.height - scroll.contentView.bounds.height
        XCTAssertGreaterThan(end, 100)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, end, accuracy: 2)
        #else
        try await host.waitForAppearance()
        host.view.layoutIfNeeded()
        let scroll = try XCTUnwrap(descendants(of: host.view).compactMap { $0 as? UIScrollView }
            .first { $0.contentSize.height > $0.bounds.height })
        let end = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        XCTAssertTrue(scroll.isScrollEnabled)
        XCTAssertGreaterThan(end, 100)
        scroll.setContentOffset(CGPoint(x: 0, y: end), animated: false)
        XCTAssertEqual(scroll.contentOffset.y, end, accuracy: 2)
        #endif
    }

    #if os(macOS)
    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
    #else
    private func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
    #endif

    func testReleaseHighlightSymbolsExist() {
        for highlight in WhatsNewCatalog.current.highlights {
            #if os(macOS)
            XCTAssertNotNil(NSImage(systemSymbolName: highlight.symbol, accessibilityDescription: nil), highlight.symbol)
            #else
            XCTAssertNotNil(UIImage(systemName: highlight.symbol), highlight.symbol)
            #endif
        }
    }

    func testSheetRendersAtAdaptiveSizesAndLargeText() async throws {
        #if os(macOS)
        let sizes: [(CGFloat, CGFloat)] = [(440, 420), (580, 620), (720, 850)]
        #else
        let sizes: [(CGFloat, CGFloat)] = UIDevice.current.userInterfaceIdiom == .pad
            ? [(420, 740), (600, 700), (840, 900)] : [(375, 667), (402, 874), (956, 660)]
        #endif
        for (width, height) in sizes {
            for largeText in [false, true] {
                let content = WhatsNewView(release: WhatsNewCatalog.current, onDone: {})
                    .environment(\.dynamicTypeSize, largeText ? .accessibility3 : .large)
                    .preferredColorScheme(largeText ? .dark : .light)
                    .frame(width: width, height: height)
                #if os(macOS)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: largeText ? .darkAqua : .aqua)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                defer { window.close(); window.contentView = nil }
                #else
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let host = SnapshotHostingController(rootView: content)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: width, height: height)
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                #endif
                try await Task.sleep(for: .milliseconds(150))
                #if os(macOS)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let image = NSImage(size: host.bounds.size)
                image.addRepresentation(bitmap)
                #else
                try await host.waitForAppearance()
                host.view.layoutIfNeeded()
                let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                #endif
                XCTAssertEqual(image.size.width, width, accuracy: 1)
                XCTAssertEqual(image.size.height, height, accuracy: 1)
                let attachment = XCTAttachment(image: image)
                attachment.name = "WhatsNew-\(Int(width))x\(Int(height))-largeText-\(largeText)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }
}
