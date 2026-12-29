import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TaskEditorCatalogPresentationTests: XCTestCase {
    func testDisabledAndReadyRowsKeepIdenticalDimensions() {
        for width: CGFloat in [320, 760] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                for title in ["Board", "Column", "List"] {
                    let row = TaskEditorCatalogSelectionRow(title: title,
                        value: "Release planning and acceptance", action: {})
                        .frame(width: width)
                        .environment(\.dynamicTypeSize, typeSize)
                    let ready = fittingSize(row)
                    let loading = fittingSize(row.disabled(true))
                    XCTAssertEqual(ready.width, loading.width, accuracy: 1)
                    XCTAssertEqual(ready.height, loading.height, accuracy: 1)
                    XCTAssertGreaterThanOrEqual(ready.height, 44)
                }
            }
        }
    }

    func testLoadingIndicatorDoesNotChangeHeaderDimensions() {
        for width: CGFloat in [320, 760] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let ready = fittingSize(TaskEditorCatalogSectionHeader(isLoading: false)
                    .font(.caption).frame(width: width).environment(\.dynamicTypeSize, typeSize))
                let loading = fittingSize(TaskEditorCatalogSectionHeader(isLoading: true)
                    .font(.caption).frame(width: width).environment(\.dynamicTypeSize, typeSize))
                XCTAssertEqual(ready.width, loading.width, accuracy: 1)
                XCTAssertEqual(ready.height, loading.height, accuracy: 1)
            }
        }
    }

    func testCatalogLoadingAndReadyPresentationsInBothAppearances() async throws {
        for width: CGFloat in [360, 760] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    for isLoading in [true, false] {
                        let content = CatalogLocationFixture(isLoading: isLoading)
                            .frame(width: width, height: 860)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, typeSize)
                            .preferredColorScheme(scheme)
                        #if os(macOS)
                        let host = NSHostingView(rootView: content)
                        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 860),
                            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                        window.contentView = host
                        window.makeKeyAndOrderFront(nil)
                        defer { window.close(); window.contentView = nil }
                        #else
                        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                        let window = UIWindow(windowScene: scene)
                        let host = UIHostingController(rootView: content)
                        window.rootViewController = host
                        window.frame = CGRect(x: 0, y: 0, width: width, height: 860)
                        window.makeKeyAndVisible()
                        host.view.frame = CGRect(x: 0, y: 0, width: width, height: 860)
                        defer { window.isHidden = true; window.rootViewController = nil }
                        #endif
                        try await Task.sleep(for: .milliseconds(150))
                        #if os(macOS)
                        host.layoutSubtreeIfNeeded()
                        let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: representation)
                        let image = NSImage(size: host.bounds.size)
                        image.addRepresentation(representation)
                        #else
                        host.view.layoutIfNeeded()
                        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                        }
                        #endif
                        let capture = XCTAttachment(image: image)
                        capture.name = "Editor catalog \(Int(width)) \(scheme) \(typeSize) \(isLoading ? "loading" : "ready")"
                        capture.lifetime = .keepAlways; add(capture)
                    }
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

private struct CatalogLocationFixture: View {
    let isLoading: Bool

    var body: some View {
        #if os(macOS)
        ScrollView {
            VStack(spacing: 16) {
                KTDesktopSectionSurface { location }
                KTDesktopSectionSurface { summary }
            }.padding(24)
        }
        .background(Color.ktGroupedBackground)
        #else
        Form {
            location
            summary
        }
        #endif
    }

    private var location: some View {
        Section {
            TaskEditorCatalogSelectionRow(title: "Board", value: "Release planning", action: {})
                .disabled(isLoading)
            TaskEditorCatalogSelectionRow(title: "Column", value: "In Progress", action: {})
                .disabled(isLoading)
            Picker("Priority", selection: .constant(Priority.high)) {
                Text("High").tag(Priority.high)
            }
        } header: {
            TaskEditorCatalogSectionHeader(isLoading: isLoading)
        }
    }

    private var summary: some View {
        Section {
            LabeledContent("Board", value: "Release planning")
            LabeledContent("Column", value: "In Progress")
            LabeledContent("Checklist", value: "0/4")
        } header: {
            Text("Summary")
        }
    }
}
