import SwiftUI
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import KanbanTasker

@MainActor
final class SelectedTagChipPresentationTests: XCTestCase {
    func testWrappedSelectedTagsKeepTargetsWithoutAdditionalRowGaps() {
        let content = FlowLayout(spacing: 8, rowSpacing: 0, constrainToWidth: true) {
            SelectedTagChip(name: "Long release tag one", color: .orange) {}.frame(width: 180)
            SelectedTagChip(name: "Long release tag two", color: .blue) {}.frame(width: 180)
            SelectedTagChip(name: "Long release tag three", color: .green) {}.frame(width: 180)
        }
        .frame(width: 200)
        .environment(\.dynamicTypeSize, .large)

        #if os(macOS)
        let size = NSHostingView(rootView: content).fittingSize
        #else
        let size = UIHostingController(rootView: content).sizeThatFits(in: CGSize(width: 200, height: 500))
        #endif

        XCTAssertEqual(size.height, 132, accuracy: 1)
    }

    func testPendingSelectedTagKeepsItsTargetAndSizeWhenColorArrives() {
        let pending = SelectedTagChip(name: "Release", color: nil) {}
        let resolved = SelectedTagChip(name: "Release", color: .purple) {}
        #if os(macOS)
        let pendingSize = NSHostingView(rootView: pending).fittingSize
        let resolvedSize = NSHostingView(rootView: resolved).fittingSize
        #else
        let pendingSize = UIHostingController(rootView: pending).sizeThatFits(in: CGSize(width: 320, height: 200))
        let resolvedSize = UIHostingController(rootView: resolved).sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
        XCTAssertGreaterThanOrEqual(pendingSize.height, 44)
        XCTAssertEqual(pendingSize.width, resolvedSize.width, accuracy: 0.5)
        XCTAssertEqual(pendingSize.height, resolvedSize.height, accuracy: 0.5)
    }

    func testTouchTargetWithoutOversizedBadgeLayout() {
        let content = SelectedTagChip(name: "test", color: .orange) {}
            .environment(\.dynamicTypeSize, .large)
        #if os(macOS)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        #else
        let host = UIHostingController(rootView: content)
        let size = host.sizeThatFits(in: CGSize(width: 320, height: 200))
        #endif
        XCTAssertEqual(size.height, 44, accuracy: 1)
        XCTAssertGreaterThanOrEqual(size.width, 44)
        XCTAssertLessThan(size.width, 120, "Short tags must remain content-sized")
    }

    func testCompactBadgesRenderInBothAppearancesAndLargeText() throws {
        for appearance in [ColorScheme.light, .dark] {
            for typeSize in [DynamicTypeSize.large, .accessibility3] {
                let content = FlowLayout(spacing: 8) {
                    SelectedTagChip(name: "test", color: .orange) {}
                    SelectedTagChip(name: "Release checklist", color: .blue) {}
                    SelectedTagChip(name: "Longer tag name", color: .purple) {}
                }
                .padding(24).frame(width: 360, height: 240, alignment: .topLeading)
                .background(Color.ktGroupedBackground)
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.colorScheme, appearance)
                let renderer = ImageRenderer(content: content)
                #if os(macOS)
                let image = try XCTUnwrap(renderer.nsImage)
                #else
                let image = try XCTUnwrap(renderer.uiImage)
                #endif
                let attachment = XCTAttachment(image: image)
                attachment.name = "Selected tags \(appearance) \(typeSize)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }
}
