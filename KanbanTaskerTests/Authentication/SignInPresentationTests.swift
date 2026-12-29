import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

/// Offline presentation fixtures; never start provider sign-in or reuse a live session.
@MainActor
final class SignInPresentationTests: XCTestCase {
    #if os(iOS)
    func testSignInCentersAcrossAsymmetricSystemInsetsAndResizing() async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://signin-centering.invalid")!
        configuration.localDevAuthEnabled = false
        configuration.googleSignInEnabled = true
        let store = WorkspaceStore(configuration: configuration)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: SignInView().environment(store).preferredColorScheme(.light))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        // Reuse the same view through folded/unfolded-sized transitions. Include
        // both system-strip sides and ordinary phone/tablet symmetric baselines.
        for (width, height, left, right) in [
            (402.0, 874.0, 0.0, 0.0), (1000, 700, 0, 88),
            (1000, 700, 88, 0), (744, 1133, 0, 0),
            (844, 390, 44, 44), (402, 874, 0, 0)
        ] {
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            host.view.frame = window.bounds
            host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
            try await Task.sleep(for: .milliseconds(250))
            host.view.layoutIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            // Measure the actual rendered primary button, not just layout math.
            let cgImage = try XCTUnwrap(image.cgImage)
            var pixels = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
            try pixels.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: cgImage.width, height: cgImage.height,
                    bitsPerComponent: 8, bytesPerRow: cgImage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            }
            var widest: (min: Int, max: Int)?
            for y in 0..<cgImage.height {
                var first: Int?
                var last = 0
                for x in 0..<cgImage.width {
                    let i = (y * cgImage.width + x) * 4
                    if pixels[i] < 70 && pixels[i + 1] > 70 && pixels[i + 1] < 210 && pixels[i + 2] > 220 {
                        if first == nil { first = x }
                        last = x
                    }
                }
                if let first, last - first > (widest.map { $0.max - $0.min } ?? 100) {
                    widest = (first, last)
                }
            }
            let button = try XCTUnwrap(widest, "Missing visible sign-in button")
            XCTAssertEqual(Double(button.min + button.max + 1) / 2, Double(cgImage.width) / 2,
                accuracy: 2, "Sign-in is off center at \(width)x\(height), insets \(left)/\(right)")
            let usableWidth = host.view.bounds.width - host.view.safeAreaInsets.left - host.view.safeAreaInsets.right
            XCTAssertLessThanOrEqual(CGFloat(button.max - button.min + 1), usableWidth - 46,
                "Centering must preserve the original safe viewport's usable width")
            // The panel is capped at 480pt with 24pt outer margins and at most
            // 22pt inner padding per side. Catch accidental double-insetting,
            // which can remain centered but truncate the provider labels.
            XCTAssertGreaterThanOrEqual(CGFloat(button.max - button.min + 1),
                min(480, usableWidth - 48) - 44 - 2,
                "Centering must not narrow the existing provider buttons")
            let capture = XCTAttachment(image: image)
            capture.name = "Sign-in centering \(width)x\(height) \(left)-\(right)"
            capture.lifetime = .keepAlways
            add(capture)
        }
    }
    #endif

    func testVisibleSignInUpdatesWhenRecoveryCompletesWithoutRelaunch() async throws {
        try await inspect(width: 402, height: 900, typeSize: .large, exerciseRecovery: true)
    }

    func testShortViewportHasScrollingRecoveryWithoutChangingPortraitCentering() async throws {
        // The server form has a single button instead of three providers.
        try await inspect(width: 844, height: AppConfiguration.independent ? 220 : 320, typeSize: .large, expectsOverflow: true)
        try await inspect(width: 402, height: 820, typeSize: .large, expectsOverflow: false)
    }

    func testSignInSurfacesRemainReadableWithLargeTextAndErrorCopy() async throws {
        let sizes: [(CGFloat, CGFloat)] = [(360, 600), (420, 500), (800, 900)]
        for scheme in [ColorScheme.light, .dark] {
            for (width, height) in sizes {
                try await inspect(width: width, height: height, typeSize: .accessibility3,
                    scheme: scheme, error: "Sign-in could not be completed. Please try again.")
            }
        }
    }

    private func inspect(width: CGFloat, height: CGFloat, typeSize: DynamicTypeSize,
                         scheme: ColorScheme = .light, error: String? = nil,
                         expectsOverflow: Bool? = nil, exerciseRecovery: Bool = false) async throws {
        var configuration = AppConfiguration.current
        configuration.apiBaseURL = URL(string: "https://signin-layout-\(UUID().uuidString).invalid")!
        configuration.localDevAuthEnabled = false
        configuration.googleSignInEnabled = true
        let store = WorkspaceStore(configuration: configuration)
        store.errorMessage = error
        let recovery = AccountDeletionReceiptStore(baseURL: configuration.apiBaseURL, accountID: 7)
        addTeardownBlock { try await recovery.clear() }
        if exerciseRecovery {
            try await recovery.write(.init(receipt: "fixture-only", requestMayHaveBeenAccepted: true))
        }
        let content = SignInView().environment(store)
            .environment(\.dynamicTypeSize, typeSize)
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme)
            .frame(width: width, height: height)
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close(); window.contentView = nil }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: content)
        window.rootViewController = host
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.makeKeyAndVisible()
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        defer { window.isHidden = true; window.rootViewController = nil }
        #endif
        // Keep the same hosting view alive through receipt changes, matching the
        // sign-in screen visible while deletion finishes or its sheet is dismissed.
        for phase in 0..<(exerciseRecovery ? 3 : 1) {
            if phase == 1 {
                try await recovery.write(.init(receipt: nil, requestMayHaveBeenAccepted: false,
                                         completedOperationID: "qa-completed"))
            } else if phase == 2 {
                store.signInNoticeMessage = "Account deleted."
                try await recovery.clear()
            }
            try await Task.sleep(for: .milliseconds(250))
            #if os(macOS)
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(findScroll(in: host))
            let viewportHeight = scroll.contentView.bounds.height
            let contentHeight = try XCTUnwrap(scroll.documentView).frame.height
            let representation = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: representation)
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(representation)
            #else
            host.view.layoutIfNeeded()
            let scroll = try XCTUnwrap(findScroll(in: host.view))
            let viewportHeight = scroll.bounds.height
            let contentHeight = scroll.contentSize.height
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            #endif
            if let expectsOverflow {
                if expectsOverflow { XCTAssertGreaterThan(contentHeight, viewportHeight) }
                else { XCTAssertLessThanOrEqual(contentHeight, viewportHeight + 2) }
            }
            let capture = XCTAttachment(image: image)
            capture.name = "Sign in \(Int(width))x\(Int(height)) \(scheme) \(typeSize) phase \(phase)"
            capture.lifetime = .keepAlways
            add(capture)
        }
    }

    #if os(macOS)
    private func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.compactMap { findScroll(in: $0) }.first
    }
    #else
    private func findScroll(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        return view.subviews.compactMap { findScroll(in: $0) }.first
    }
    #endif
}
