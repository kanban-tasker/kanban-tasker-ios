import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TodayHeaderPresentationTests: XCTestCase {
    func testRefreshStatesHaveAnIdenticalMinimumTarget() {
        for busy in [false, true] {
            let view = TodayRefreshButton(isRefreshing: busy, action: {})
            #if os(macOS)
            let size = NSHostingView(rootView: view).fittingSize
            #else
            let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 500, height: 500))
            #endif
            XCTAssertEqual(size.width, 44, accuracy: 1)
            XCTAssertEqual(size.height, 44, accuracy: 1)
        }
    }

    func testTouchHeaderFitsNarrowWideAndLargeTextWithoutClipping() async throws {
        for width: CGFloat in [320, 402, 420, 800, 1024] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    let measurement = TodayHeaderMeasurement()
                    let content = TodayTouchHeader {
                        TodayTouchActions(isRefreshing: false, canStartTask: true,
                            refresh: {}, startTask: {})
                    }
                    .environment(KoraPresentationCoordinator())
                    .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                    .environment(\.dynamicTypeSize, typeSize)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
                    .frame(width: width)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measurement.size = $0 }
                    .background(Color.ktGroupedBackground)
                    .frame(width: width, height: 360, alignment: .top)
                    .ignoresSafeArea()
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
                    XCTAssertEqual(height, 360, accuracy: 1)
                    try await Task.sleep(for: .milliseconds(100))
                    XCTAssertEqual(measurement.size.width, width, accuracy: 1)
                    XCTAssertGreaterThan(measurement.size.height, 44)
                    XCTAssertLessThan(measurement.size.height, 300,
                        "The intrinsic header must fit fully inside its snapshot without clipped actions or subtitle")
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
                    capture.name = "Today header \(Int(width)) \(scheme) \(typeSize)"
                    capture.lifetime = .keepAlways; add(capture)
                }
            }
        }
    }
}

@MainActor
private final class TodayHeaderMeasurement {
    var size: CGSize = .zero
}
