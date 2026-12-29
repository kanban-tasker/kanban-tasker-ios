import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

/// Presentation-only fixtures. No live model calls, ordering writes or purchases.
@MainActor
final class CompactActionPresentationTests: XCTestCase {
    func testReorderLabelReservesAMinimumTargetInBothEnabledStates() {
        for enabled in [false, true] {
            for size in [DynamicTypeSize.large, .accessibility3] {
                let button = BoardTaskReorderButton(columnName: "Backlog", isEnabled: enabled, action: {})
                    .environment(\.dynamicTypeSize, size)
                let fitted = fittingSize(button)
                XCTAssertGreaterThanOrEqual(fitted.width, 44)
                XCTAssertGreaterThanOrEqual(fitted.height, 44)
            }
        }
    }

    func testSendBusyAndDisabledStatesKeepIdenticalDimensions() {
        for busy in [false, true] {
            for enabled in [false, true] {
                let size = fittingSize(KoraSendButton(isBusy: busy, canSend: enabled, action: {}))
                XCTAssertEqual(size.width, 44, accuracy: 1)
                XCTAssertEqual(size.height, 44, accuracy: 1)
            }
        }
    }

    func testAccessibleSectionHeaderDoesNotStackAccessoryLetters() {
        let panel = SectionPanel(title: "Backlog", subtitle: "2 tasks", accessory: AnyView(
            BoardTaskReorderButton(columnName: "Backlog", isEnabled: true, action: {})
        )) { Text("Content") }
        .frame(width: 280)
        .environment(\.dynamicTypeSize, .accessibility3)
        XCTAssertLessThan(fittingSize(panel).height, 260,
            "Place the accessory below the heading instead of squeezing its letters vertically")
    }

    func testReorderAndComposerRenderAtNarrowWideAndAccessibilitySizes() async throws {
        for width: CGFloat in [280, 360, 800] {
            for scheme in [ColorScheme.light, .dark] {
                for textSize in [DynamicTypeSize.large, .accessibility3] {
                    let content = VStack(alignment: .leading, spacing: 16) {
                        SectionPanel(title: "Backlog", subtitle: "2 tasks", accessory: AnyView(
                            BoardTaskReorderButton(columnName: "Backlog", isEnabled: true, action: {})
                        )) { Text("Task ordering uses the existing native sheet.") }
                        HStack(spacing: 10) {
                            Text("Ask Kora…").frame(maxWidth: .infinity, alignment: .leading)
                            KoraSendButton(isBusy: false, canSend: true, action: {})
                            KoraSendButton(isBusy: true, canSend: false, action: {})
                        }
                        ChatBubble(message: AiChatMessage(role: .assistant,
                            content: "**Release review**\n\n[Open task](/workspaces/7/boards/8/tasks/9)", chargedCredits: 1),
                            onCopy: { _ in }, onOpenTaskLink: { _ in })
                    }
                    .padding(16).frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(Color.ktGroupedBackground)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, textSize)
                    .preferredColorScheme(scheme)
                    #if os(macOS)
                    let host = NSHostingView(rootView: content)
                    let height = host.fittingSize.height
                    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                        styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host; window.makeKeyAndOrderFront(nil)
                    defer { window.close(); window.contentView = nil }
                    #else
                    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                    let host = UIHostingController(rootView: content)
                    let height = host.sizeThatFits(in: CGSize(width: width, height: 2_000)).height
                    let window = UIWindow(windowScene: scene)
                    window.frame = CGRect(x: 0, y: 0, width: width, height: height)
                    window.rootViewController = host; window.makeKeyAndVisible()
                    host.view.frame = window.bounds
                    defer { window.isHidden = true; window.rootViewController = nil }
                    #endif
                    try await Task.sleep(for: .milliseconds(150))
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
                    XCTAssertEqual(image.size.width, width, accuracy: 1)
                    let capture = XCTAttachment(image: image)
                    capture.name = "Compact actions \(Int(width)) \(scheme) \(textSize)"
                    capture.lifetime = .keepAlways; add(capture)
                }
            }
        }
    }

    private func fittingSize<V: View>(_ view: V) -> CGSize {
        #if os(macOS)
        NSHostingView(rootView: view).fittingSize
        #else
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 800, height: 1_000))
        #endif
    }
}
