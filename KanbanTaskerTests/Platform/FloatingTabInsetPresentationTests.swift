import SwiftUI
import XCTest
@testable import KanbanTasker

#if os(iOS)
import UIKit

@MainActor
final class FloatingTabInsetPresentationTests: XCTestCase {
    func testMountedClearanceMatchesNativeToolbarEnvironmentAfterResizing() async throws {
        guard #available(iOS 27.1, *) else {
            throw XCTSkip("Native vertical toolbar placement requires iOS 27.1")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        var sample: (edge: HorizontalEdge?, clearance: CGFloat)?
        let host = UIHostingController(rootView: TabView {
            FloatingTabInsetFixture { edge, clearance in
                sample = (edge, clearance)
            }
            .tabItem { Label("Today", systemImage: "sun.max") }
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        for size in [CGSize(width: 402, height: 874), CGSize(width: 960, height: 640),
                     CGSize(width: 640, height: 960), CGSize(width: 402, height: 874)] {
            sample = nil
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            try await Task.sleep(for: .milliseconds(300))
            host.view.layoutIfNeeded()
            let measurement = try XCTUnwrap(sample)
            XCTAssertEqual(measurement.clearance,
                KTFloatingTabClearance.bottom(verticalEdge: measurement.edge), accuracy: 1)
            let note = XCTAttachment(string: "Viewport \(size); native edge \(String(describing: measurement.edge)); bottom clearance \(measurement.clearance)")
            note.lifetime = .keepAlways
            add(note)
        }
    }
}

@available(iOS 27.1, *)
private struct FloatingTabInsetFixture: View {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    let sample: @MainActor (HorizontalEdge?, CGFloat) -> Void

    var body: some View {
        GeometryReader { outer in
            GeometryReader { inner in
                Color.clear
                    .task(id: FloatingTabLayout(outer: outer.size, inner: inner.size, edge: toolbarVerticalEdge)) {
                        sample(toolbarVerticalEdge, outer.size.height - inner.size.height)
                    }
            }
            .ktFloatingTabInset()
        }
    }
}

private struct FloatingTabLayout: Equatable {
    let outer: CGSize
    let inner: CGSize
    let edge: HorizontalEdge?
}
#endif
