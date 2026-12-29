import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor @Observable
private final class TodayAccessTestInputs {
    var checking = false
    var mayRetain = false
    var scope = 1
}

/// Real native loading presentation, held without live Billing/authentication.
/// Widths describe the available detail pane, not the whole split-view window.
@MainActor
final class WorkspaceAccessCheckingPresentationTests: XCTestCase {
    func testRenewalBurstKeepsMountedDashboardButNeverEnablesActionsWhileChecking() async throws {
        struct Probe: View {
            @Environment(\.isEnabled) var enabled
            let appeared: () -> Void
            let changed: (Bool) -> Void
            let disappeared: () -> Void
            var body: some View {
                Text("Today").onAppear(perform: appeared).onDisappear(perform: disappeared)
                    .onChange(of: enabled, initial: true) { _, value in changed(value) }
            }
        }
        struct Harness: View {
            let inputs: TodayAccessTestInputs
            let probe: Probe
            var body: some View {
                TodayAccessContent(needsCheck: inputs.checking, mayRetain: inputs.mayRetain) { probe }
                    .id(inputs.scope)
            }
        }
        let inputs = TodayAccessTestInputs()
        var mounts = 0, unmounts = 0
        var enabled: Bool?
        let content = Harness(inputs: inputs, probe: Probe(appeared: { mounts += 1 },
            changed: { enabled = $0 }, disappeared: { unmounts += 1 }))
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        func waitFor(_ predicate: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(predicate(), line: line)
        }
        try await waitFor { mounts == 1 && enabled == true }
        inputs.mayRetain = true
        for _ in 0..<3 {
            inputs.checking = true
            try await waitFor { enabled == false }
            inputs.checking = false
            try await waitFor { enabled == true }
        }
        XCTAssertEqual(mounts, 1)
        XCTAssertEqual(unmounts, 0)
        inputs.checking = true
        inputs.scope = 2
        try await waitFor { unmounts == 1 }
        XCTAssertEqual(mounts, 1, "A new scope must not mount from the previous scope’s verification")
        inputs.checking = false
        try await waitFor { mounts == 2 }
        inputs.checking = true
        inputs.mayRetain = false
        try await waitFor { unmounts == 2 }
    }

    func testAccessCheckingPlacementAcrossDetailSizesAndAppearances() async throws {
        #if os(macOS)
        let device = KTDeviceClass.desktop
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = [
            (420, 600, .large), (760, 760, .large), (1440, 850, .large),
            (600, 320, .large), (420, 600, .accessibility3)
        ]
        #else
        let isTablet = UIDevice.current.userInterfaceIdiom == .pad
        let device: KTDeviceClass = isTablet ? .tablet : .phone
        let sizes: [(CGFloat, CGFloat, DynamicTypeSize)] = isTablet ? [
            (420, 740, .large), (720, 900, .large), (1024, 720, .large),
            (600, 320, .large), (420, 740, .accessibility3)
        ] : [(402, 780, .large), (402, 780, .accessibility3)]
        #endif
        for scheme in [ColorScheme.light, .dark] {
            for (width, height, textSize) in sizes {
                let platform = KTPlatformContext(deviceClass: device,
                    layoutWidth: width < 600 ? .compact : .regular)
                let content = WorkspaceAccessCheckingView()
                    .environment(\.ktPlatformContext, platform)
                    .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular)
                    .environment(\.dynamicTypeSize, textSize)
                    .environment(\.colorScheme, scheme)
                    .preferredColorScheme(scheme)
                    .frame(width: width, height: height)
                #if os(macOS)
                let host = NSHostingView(rootView: content)
                let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host; window.makeKeyAndOrderFront(nil)
                defer { window.close(); window.contentView = nil }
                #else
                let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let host = UIHostingController(rootView: content)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: width, height: height)
                window.rootViewController = host; window.makeKeyAndVisible()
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
                XCTAssertEqual(image.size.height, height, accuracy: 1)
                let capture = XCTAttachment(image: image)
                capture.name = "Workspace checking \(device) \(Int(width))x\(Int(height)) \(textSize) \(scheme)"
                capture.lifetime = .keepAlways; add(capture)
            }
        }
    }
}
