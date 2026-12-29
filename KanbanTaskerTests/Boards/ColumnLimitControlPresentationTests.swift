import SwiftUI
import XCTest
@testable import KanbanTasker

@MainActor
final class ColumnLimitControlPresentationTests: XCTestCase {
    func testLimitedColumnReservesSeparateControlRowsAndGap() {
        let unlimited = fittedSize(hasLimit: false, width: 320)
        let limited = fittedSize(hasLimit: true, width: 320)
        XCTAssertGreaterThanOrEqual(unlimited.height, 44)
        XCTAssertGreaterThanOrEqual(limited.height, 100, "Two44-point rows separated by12 points")
        XCTAssertGreaterThanOrEqual(limited.height - unlimited.height, 56)
    }

    func testLimitedAndUnlimitedControlsRenderAcrossPlatformsWidthsAndTextSizes() async throws {
        for width: CGFloat in [280, 360, 720] {
            for scheme in [ColorScheme.light, .dark] {
                for size in [DynamicTypeSize.large, .accessibility3] {
                    for hasLimit in [false, true] {
                        let content = ColumnLimitControl(
                            hasTaskLimit: .constant(hasLimit), limit: .constant(10))
                            .frame(width: width).padding(16)
                            .frame(width: width + 32, height: 240, alignment: .topLeading)
                            .background(Color.ktGroupedBackground)
                            .environment(\.colorScheme, scheme)
                            .environment(\.dynamicTypeSize, size)
                            .preferredColorScheme(scheme)
                        #if os(macOS)
                        let host = NSHostingView(rootView: content)
                        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width + 32, height: 240),
                            styleMask: [.titled], backing: .buffered, defer: false)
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
                        window.frame = CGRect(x: 0, y: 0, width: width + 32, height: 240)
                        window.makeKeyAndVisible()
                        host.view.frame = window.bounds
                        defer { window.isHidden = true; window.rootViewController = nil }
                        #endif
                        // Native switch/stepper views require hosting; ImageRenderer
                        // substitutes unavailable-content markers for their controls.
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
                        XCTAssertEqual(image.size.width, width + 32, accuracy: 1)
                        XCTAssertGreaterThanOrEqual(image.size.height, hasLimit ? 132 : 76)
                        let capture = XCTAttachment(image: image)
                        capture.name = "Column limit \(hasLimit) \(Int(width)) \(scheme) \(size)"
                        capture.lifetime = .keepAlways
                        add(capture)
                    }
                }
            }
        }
    }

    private func fittedSize(hasLimit: Bool, width: CGFloat) -> CGSize {
        let view = ColumnLimitControl(hasTaskLimit: .constant(hasLimit), limit: .constant(10))
            .environment(\.dynamicTypeSize, .large)
        #if os(macOS)
        return NSHostingView(rootView: view.frame(width: width)).fittingSize
        #else
        return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1_000))
        #endif
    }
}
