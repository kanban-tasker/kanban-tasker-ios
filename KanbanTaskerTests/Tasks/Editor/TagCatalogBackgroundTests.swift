import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class TagCatalogBackgroundTests: XCTestCase {
    func testManagerUsesNeutralGroupedSurfaceInBothAppearances() async throws {
        let store = WorkspaceStore()
        // No authenticated owner: rendering must not load or mutate live tags.
        for scheme in [ColorScheme.light, .dark] {
            let content = ZStack {
                Color.green
                EditorTagsCatalogView().environment(store)
            }
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme)
            .frame(width: 520, height: 740)
            #if os(macOS)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 740),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close(); window.contentView = nil }
            #else
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let host = UIHostingController(rootView: content)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 520, height: 740)
            window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif
            try await Task.sleep(for: .milliseconds(150))
            #if os(macOS)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let cgImage = try XCTUnwrap(bitmap.cgImage)
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(bitmap)
            var expected = NSColor.windowBackgroundColor
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                expected = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)!
            }
            let expectedRGB = [expected.redComponent, expected.greenComponent, expected.blueComponent]
            #else
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let expected = UIColor.systemGroupedBackground.resolvedColor(with:
                UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            expected.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            let expectedRGB = [red, green, blue]
            #endif
            var pixels = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: cgImage.width,
                    height: cgImage.height, bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            }
            // Sample clear content space, away from navigation/search controls.
            let index = ((cgImage.height / 2) * cgImage.width + cgImage.width / 2) * 4
            for channel in 0..<3 {
                XCTAssertEqual(CGFloat(pixels[index + channel]) / 255, expectedRGB[channel], accuracy: 0.035,
                    "Catalog must use the system grouped surface, not a plain or tinted backing (\(scheme))")
            }
            let capture = XCTAttachment(image: image)
            capture.name = "Manage tag catalog neutral background \(scheme)"
            capture.lifetime = .keepAlways
            add(capture)
        }
    }
}
