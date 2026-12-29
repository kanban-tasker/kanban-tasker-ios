import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class KoraMessageAccessibilityTests: XCTestCase {
    #if os(macOS)
    func testMacTranscriptRendersSelectableMarkdownAndTaskLinkWithoutLabelRecursion() async throws {
        let content = "## Found task\n\n**QA task** is ready.\n\n- [Open QA task](/boards?workspaceId=42&taskId=61&boardId=7)"
        let host = NSHostingView(rootView: VStack {
            ChatBubble(message: AiChatMessage(role: .user, content: "Find the QA task"), onCopy: { _ in }, onOpenTaskLink: { _ in })
            ChatBubble(message: AiChatMessage(role: .assistant, content: content, chargedCredits: 1), onCopy: { _ in }, onOpenTaskLink: { _ in })
        }.padding().environment(\.ktPlatformContext, KTPlatformContext(deviceClass: .desktop, layoutWidth: .regular)))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 680, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        var visited = Set<ObjectIdentifier>()
        var text: [String] = []
        func inspect(_ object: Any) {
            guard let element = object as? NSObject,
                  visited.insert(ObjectIdentifier(element)).inserted else { return }
            for selector in [#selector(NSAccessibilityProtocol.accessibilityLabel), #selector(NSAccessibilityProtocol.accessibilityValue)] {
                if element.responds(to: selector), let value = element.perform(selector)?.takeUnretainedValue() as? String { text.append(value) }
            }
            let children = #selector(NSAccessibilityProtocol.accessibilityChildren)
            if element.responds(to: children) {
                for child in element.perform(children)?.takeUnretainedValue() as? [Any] ?? [] { inspect(child) }
            }
            if let view = element as? NSView { for child in view.subviews { inspect(child) } }
        }
        inspect(host)
        XCTAssertTrue(text.contains("Find the QA task"))
        XCTAssertTrue(text.contains("Found task"))
        XCTAssertTrue(text.contains("Open QA task"))
        // Plain SwiftUI captions/buttons are virtual AX nodes, not necessarily
        // native NSView descendants. Their full hierarchy is checked externally;
        // this in-process test checks the selectable native text and rendering.
        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: representation)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        let snapshot = XCTAttachment(image: image)
        snapshot.name = "Mac Kora selectable user and Markdown response fixture"
        snapshot.lifetime = .keepAlways
        add(snapshot)
    }

    func testSelectableUserMessageRetainsNativeText() async throws {
        for width in [280.0, 680.0] {
            let message = "Find the QA task and return a clickable link. Do not change anything."
            let host = NSHostingView(rootView: KoraUserMessageText(content: message, onCopy: { _ in }))
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 240),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()

            // Query the real hosted accessibility objects repeatedly. Also run
            // external XCTest hierarchy queries: these exercise AppKit's AX
            // attribute bridge, where macOS 27's recursive override crashed.
            for _ in 0..<3 {
                var visited = Set<ObjectIdentifier>()
                var labels: [String] = []
                var values: [String] = []
                func inspect(_ object: Any) {
                    guard let element = object as? NSObject,
                          visited.insert(ObjectIdentifier(element)).inserted else { return }
                    // SwiftUI's generated accessibility objects implement these
                    // public selectors without necessarily declaring protocol
                    // conformance. Do not silently skip them with a protocol cast.
                    func attribute(_ selector: Selector) -> Any? {
                        guard element.responds(to: selector) else { return nil }
                        return element.perform(selector)?.takeUnretainedValue()
                    }
                    if let label = attribute(#selector(NSAccessibilityProtocol.accessibilityLabel)) as? String { labels.append(label) }
                    if let value = attribute(#selector(NSAccessibilityProtocol.accessibilityValue)) as? String { values.append(value) }
                    for child in attribute(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [] { inspect(child) }
                    if let view = element as? NSView {
                        for child in view.subviews { inspect(child) }
                    }
                }
                inspect(host)
                XCTAssertTrue((labels + values).contains(message), "Native message text must remain exposed")
                // The hint is a SwiftUI AX override; direct NSObject method calls
                // can bypass it. Check "Your message" via external AX inspection,
                // rather than requiring it from an in-process native-view walk.
                XCTAssertFalse(labels.contains("You said: \(message)"), "Do not override the Mac selectable-text label")
            }
        }
    }
    #elseif os(iOS)
    func testPhoneAndTabletMessageRenderingMatchesOriginalPresentation() throws {
        let message = "Find the QA task and return a clickable link. Do not change anything."
        // This is the exact pre-fix iOS/iPadOS text composition. The Mac-only
        // accessibility workaround must not change its rendered appearance.
        let original = Text(message)
            .font(.body)
            .textSelection(.enabled)
            .contextMenu {
                Button {} label: { Label("Copy Message", systemImage: "doc.on.doc") }
            }
            .accessibilityLabel("You said: \(message)")
        for width in [320.0, 600.0, 900.0] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    func render<V: View>(_ view: V) throws -> Data {
                        let renderer = ImageRenderer(content: view
                            .frame(width: width, height: 320, alignment: .topLeading)
                            .background(scheme == .dark ? Color.black : .white)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, typeSize))
                        renderer.scale = 2
                        return try XCTUnwrap(renderer.uiImage?.pngData())
                    }
                    XCTAssertEqual(try render(KoraUserMessageText(content: message, onCopy: { _ in })),
                                   try render(original), "Mobile baseline changed at width \(width), \(scheme), \(typeSize)")
                }
            }
        }
    }
    #endif
}
