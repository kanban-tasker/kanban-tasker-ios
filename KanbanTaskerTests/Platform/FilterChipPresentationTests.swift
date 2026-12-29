import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class FilterChipPresentationTests: XCTestCase {
    func testRemovableChipUsesMinimumTargetWithoutAnOversizedPill() {
        let view = FilterChip(title: "High", systemImage: "flag.fill", onRemove: {})
        #if os(macOS)
        let size = NSHostingView(rootView: view).fittingSize
        #else
        let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
        XCTAssertEqual(size.height, 44, accuracy: 1)
        XCTAssertGreaterThanOrEqual(size.width, 44)
        XCTAssertLessThan(size.width, 180)
    }

    func testStaticChipDoesNotAcquireButtonSizedSpacing() {
        let view = FilterChip(title: "High", systemImage: "flag.fill")
        #if os(macOS)
        let size = NSHostingView(rootView: view).fittingSize
        #else
        let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
        XCTAssertLessThan(size.height, 44)
    }

    func testFilterPillsRenderAtCompactAndWideWidthsInBothAppearances() throws {
        for width: CGFloat in [320, 720] {
            for scheme in [ColorScheme.light, .dark] {
                for typeSize in [DynamicTypeSize.large, .accessibility3] {
                    // ImageRenderer does not reliably draw a hosted ScrollView.
                    // Capture its vector content; live UI tests cover scrolling
                    // and the real button hit target in My Plate.
                    let view = HStack(spacing: 8) {
                        FilterChip(title: "High", systemImage: "flag.fill", onRemove: {})
                        FilterChip(title: "Release planning", systemImage: "rectangle.3.group", onRemove: {})
                        FilterChip(title: "Archived", systemImage: "archivebox", onRemove: {})
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(16)
                    .frame(width: width, height: 160, alignment: .leading)
                    .clipped()
                    .background(Color.ktGroupedBackground)
                    .environment(\.colorScheme, scheme)
                    .environment(\.dynamicTypeSize, typeSize)
                    let renderer = ImageRenderer(content: view)
                    #if os(macOS)
                    let image = try XCTUnwrap(renderer.nsImage)
                    #else
                    let image = try XCTUnwrap(renderer.uiImage)
                    #endif
                    let capture = XCTAttachment(image: image)
                    capture.name = "Filter pills \(width) \(scheme) \(typeSize)"
                    capture.lifetime = .keepAlways; add(capture)
                }
            }
        }
    }
}
